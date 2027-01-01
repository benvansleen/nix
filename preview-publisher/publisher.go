package main

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"log"
	"time"
)

func (c *cluster) prepare(ctx context.Context, service string, port, hours int) (publication, error) {
	if hours < 1 || hours > 24 {
		return publication{}, missing
	}
	s, err := c.resolve(ctx, service, port)
	if err != nil {
		return publication{}, err
	}
	now := time.Now().UTC()
	if end := now.Add(time.Duration(hours) * time.Hour); end.Before(s.Expires) {
		s.Expires = end
	}
	s.Expires = s.Expires.Truncate(time.Second)
	if !s.Expires.After(now.Add(time.Minute)) {
		return publication{}, errors.New("service near expiry")
	}
	var nonce [12]byte
	rand.Read(nonce[:])
	s.Name = fmt.Sprintf("oc-%x", nonce)
	s.Host = s.Name + "." + c.domain

	return s, nil
}
func (c *cluster) previews(ctx context.Context) ([]map[string]any, error) {
	items, err := c.list(ctx)
	if err != nil {
		return nil, err
	}
	out := []map[string]any{}
	for _, i := range items {
		s, ok := i.publication()
		if !ok || i.Metadata.DeletionTimestamp != nil || !time.Now().Before(s.Expires) {
			continue
		}
		out = append(out, map[string]any{"name": s.Name, "service": s.Service, "port": s.Port, "url": "https://" + s.Host, "expires": s.Expires, "provisioned": i.ready(s)})
	}

	return out, nil
}
func (c *cluster) revoke(ctx context.Context, name string) error {
	if !publicName.MatchString(name) {
		return missing
	}
	items, err := c.list(ctx)
	if err != nil {
		return err
	}
	for _, i := range items {
		if i.Metadata.Name == name {
			return c.remove(ctx, i)
		}
	}
	return missing
}
func (c *cluster) reap(ctx context.Context) {
	items, err := c.list(ctx)
	if err != nil {
		log.Print("preview cleanup: list failed")
		return
	}
	for _, i := range items {
		p, ok := i.publication()
		if !ok || i.Metadata.DeletionTimestamp != nil {
			continue
		}
		if errors.Is(c.valid(ctx, p), missing) {
			if c.remove(ctx, i) != nil {
				log.Printf("cleanup failed name=%s", p.Name)
			} else {
				log.Printf("expired or replaced name=%s", p.Name)
			}
		}
	}
}
