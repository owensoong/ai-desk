package main

import (
	"errors"
	"net"
	"os"
	"time"
)

type overview struct {
	Paused        int    `json:"paused"`
	Claimed       int    `json:"claimed"`
	LastHandshake string `json:"lastHandshake"`
	Registered    bool   `json:"registered"`
	FilesReady    bool   `json:"filesReady"`
	Profiles      int    `json:"profiles"`
	Tabs          int    `json:"tabs"`
	Unreachable   int    `json:"unreachable"`
}

func desktopStatus(home string, stop bool) (overview, error) {
	if stop {
		return desktopAction(home, "local_stop")
	}
	return desktopAction(home, "local_status")
}

func isDesktopAction(op string) bool {
	switch op {
	case "local_status", "local_stop", "local_pause", "local_resume":
		return true
	}
	return false
}

// Desktop controls operate across profiles and never receive page content.
func desktopAction(home, op string) (overview, error) {
	var s overview
	if !isDesktopAction(op) {
		return s, errors.New("unknown desktop action")
	}
	d := doctor(home)
	s.Registered = d["registered"] == true
	s.FilesReady = d["filesReady"] == true
	s.LastHandshake = lastLink(home)
	root, err := sockets(home)
	if err != nil {
		return s, err
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		return s, err
	}
	for _, e := range entries {
		if !keyPattern.MatchString(e.Name()) || e.IsDir() || e.Type()&os.ModeSymlink != 0 {
			continue
		}
		c, err := dialAt(root, e.Name())
		if err != nil {
			continue
		}
		s.queryProfile(c, op)
	}
	return s, nil
}

func (s *overview) queryProfile(c net.Conn, op string) {
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(3 * time.Second))
	var reply struct {
		OK      bool
		Count   int
		Paused  int
		Claimed int
	}
	if writeFrame(c, object{"op": op}) != nil || readFrame(c, &reply) != nil || !reply.OK {
		s.Unreachable++
		return
	}
	s.Profiles++
	s.Tabs += reply.Count
	s.Paused += reply.Paused
	s.Claimed += reply.Claimed
}
