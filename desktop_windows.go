package main

import (
	"encoding/binary"
	"fmt"
	"path/filepath"
	"runtime"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	taskDialog = windows.NewLazySystemDLL("comctl32.dll").NewProc("TaskDialogIndirect")
	user32     = windows.NewLazySystemDLL("user32.dll")
	kernel32   = windows.NewLazySystemDLL("kernel32.dll")
)

// TASKDIALOGCONFIG and TASKDIALOG_BUTTON are packed at 1 byte in CommCtrl.h.
// Both supported targets have 64-bit pointers. Keep all packed targets pinned
// across the synchronous call; no callback or background thread survives it.
func commandLinks(status string, resume bool) int32 {
	if taskDialog.Find() != nil || unsafe.Sizeof(uintptr(0)) != 8 {
		return -1
	}
	var pins runtime.Pinner
	defer pins.Unpin()
	address := func(ptr *uint16) uint64 { pins.Pin(ptr); return uint64(uintptr(unsafe.Pointer(ptr))) }
	pauseLink := "暂停全部交接\n暂停所有已交接的 Chrome 标签页"
	if resume {
		pauseLink = "恢复全部交接\n仅恢复批量暂停的页面，手动暂停的请在原页继续"
	}
	choices := []string{
		"打开连接指南\n加载 Chrome 扩展，复制 AI 客户端配置",
		"显示扩展文件夹\n安装时选择这个目录",
		"刷新状态\n重新统计已交给 AI 的标签页",
		pauseLink,
		"结束全部交接\n立即归还所有 Chrome 页面，保留草稿",
		"复制扩展文件夹路径\n粘贴到 Chrome 的文件夹选择框",
	}
	btn := make([]byte, 12*len(choices))
	pins.Pin(&btn[0])
	put, text := binary.LittleEndian.PutUint32, binary.LittleEndian.PutUint64
	for i, caption := range choices {
		put(btn[i*12:], uint32(100+i))
		text(btn[i*12+4:], address(wide(caption)))
	}
	cfg := make([]byte, 160)
	put(cfg, 160)
	put(cfg[20:], 0x18) // Allow cancellation and show command links.
	put(cfg[24:], 0x20)
	text(cfg[28:], address(wide("AI Desk · "+version)))
	text(cfg[44:], address(wide("Chrome 标签页管理")))
	text(cfg[52:], address(wide(status)))
	put(cfg[60:], uint32(len(choices)))
	text(cfg[64:], uint64(uintptr(unsafe.Pointer(&btn[0]))))
	put(cfg[72:], 100)
	text(cfg[132:], address(wide("日常使用只需点 Chrome 工具栏的 AI Desk 图标。关闭此窗口不会结束交接。")))
	put(cfg[156:], 320)
	var clicked int32
	hr, _, _ := taskDialog.Call(uintptr(unsafe.Pointer(&cfg[0])), uintptr(unsafe.Pointer(&clicked)), 0, 0)
	if int32(hr) < 0 {
		return -1
	}
	return clicked
}

// The panel runs on a locked OS thread. Use a message-only owner because
// EmptyClipboard with a null owner can make SetClipboardData fail.
func copyExtensionPath(path string) (err error) {
	const (
		gmemMoveable  = 0x0002
		cfUnicodeText = 13
		hwndMessage   = ^uintptr(2) // HWND_MESSAGE (-3)
	)
	data, err := windows.UTF16FromString(path)
	if err != nil {
		return err
	}
	owner, _, e := user32.NewProc("CreateWindowExW").Call(0, uintptr(unsafe.Pointer(wide("STATIC"))),
		0, 0, 0, 0, 0, 0, hwndMessage, 0, 0, 0)
	if owner == 0 {
		return fmt.Errorf("CreateWindowExW: %w", e)
	}
	defer user32.NewProc("DestroyWindow").Call(owner)

	size := uintptr(len(data)) * unsafe.Sizeof(data[0]) // Include the UTF-16 terminator.
	mem, _, e := kernel32.NewProc("GlobalAlloc").Call(gmemMoveable, size)
	if mem == 0 {
		return fmt.Errorf("GlobalAlloc: %w", e)
	}
	defer func() {
		if mem != 0 {
			kernel32.NewProc("GlobalFree").Call(mem)
		}
	}()
	dst, _, e := kernel32.NewProc("GlobalLock").Call(mem)
	if dst == 0 {
		return fmt.Errorf("GlobalLock: %w", e)
	}
	kernel32.NewProc("RtlMoveMemory").Call(dst, uintptr(unsafe.Pointer(&data[0])), size)
	// Releasing the last lock returns zero with ERROR_SUCCESS.
	if r, _, e := kernel32.NewProc("GlobalUnlock").Call(mem); r == 0 && e != windows.ERROR_SUCCESS {
		return fmt.Errorf("GlobalUnlock: %w", e)
	}

	if r, _, e := user32.NewProc("OpenClipboard").Call(owner); r == 0 {
		return fmt.Errorf("OpenClipboard: %w", e)
	}
	defer func() {
		if r, _, e := user32.NewProc("CloseClipboard").Call(); r == 0 && err == nil {
			err = fmt.Errorf("CloseClipboard: %w", e)
		}
	}()
	if r, _, e := user32.NewProc("EmptyClipboard").Call(); r == 0 {
		return fmt.Errorf("EmptyClipboard: %w", e)
	}
	if r, _, e := user32.NewProc("SetClipboardData").Call(cfUnicodeText, mem); r == 0 {
		return fmt.Errorf("SetClipboardData: %w", e)
	}
	mem = 0 // Windows owns the allocation from this point on.
	return nil
}

func controlPanel(home, guide string) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	folder := filepath.Join(home, "extension")
	message := ""
	for {
		s, err := desktopStatus(home, false)
		if err != nil {
			return err
		}
		resume := s.Tabs > 0 && s.Paused == s.Tabs
		status := fmt.Sprintf("Chrome 配置文件 %d 个 · 交接 %d 页 · AI 已连接 %d 页 · 暂停 %d 页", s.Profiles, s.Tabs, s.Claimed, s.Paused)
		if !s.Registered || !s.FilesReady {
			status += "\n本机助手未就绪，请重新运行安装程序。"
		} else if s.Tabs == 0 && s.LastHandshake == "" {
			status += "\n助手已安装，等待 Chrome 加载扩展。请打开连接指南。"
		} else if s.Tabs == 0 {
			status += "\n请在原标签页点 AI Desk 图标或按 Alt + Shift + Y。"
		}
		if s.Unreachable > 0 {
			status += "\n部分连接未响应，请在 Chrome 扩展中确认。"
		}
		switch commandLinks(message+status, resume) {
		case -1:
			alert("AI Desk", "无法显示控制面板，将打开连接指南。")
			return openGuide(guide)
		case 100:
			message = "已打开连接指南。\n"
			if err := openGuide(guide); err != nil {
				message = "无法打开连接指南：" + err.Error() + "\n"
			}
		case 101:
			message = "已显示扩展文件夹。\n"
			if err := openGuide(folder); err != nil {
				message = "无法显示扩展文件夹：" + err.Error() + "\n"
			}
		case 102:
			message = ""
		case 103:
			if s.Tabs == 0 {
				message = "暂无可暂停的交接。\n"
				continue
			}
			var result overview
			if resume {
				result, err = desktopAction(home, "local_resume")
			} else {
				result, err = desktopAction(home, "local_pause")
			}
			if err != nil || result.Unreachable > 0 {
				message = "部分交接未确认，请在 Chrome 扩展中查看。\n"
			} else {
				message = fmt.Sprintf("操作后有 %d 页处于暂停状态。\n", result.Paused)
			}
		case 104:
			ended, err := desktopStatus(home, true)
			if err != nil || ended.Unreachable > 0 {
				message = "部分交接未确认，请在 Chrome 扩展中查看。\n"
			} else {
				message = fmt.Sprintf("已结束 %d 个标签页的交接。\n", ended.Tabs)
			}
		case 105:
			message = "已复制扩展文件夹路径。\n"
			if err := copyExtensionPath(folder); err != nil {
				message = "无法复制路径：" + err.Error() + "\n"
			}
		default:
			return nil
		}
	}
}
