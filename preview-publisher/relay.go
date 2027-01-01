package main

import (
	"context"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Separate process and read-only identity. No Kubernetes lookups triggered by
// public traffic. Refresh short leases; a stuck API fails closed.
type route struct {
	publication
	until time.Time
}

type relay struct {
	mu     sync.RWMutex
	routes map[string]route
}

func (c *cluster) relay() http.Handler {
	r := &relay{}
	go func() {
		for {
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			r.refresh(ctx, c)
			cancel()
			time.Sleep(2 * time.Second)
		}
	}()
	return r
}

func (r *relay) refresh(ctx context.Context, c *cluster) {
	until := time.Now().Add(8 * time.Second)
	next := map[string]route{}
	items, err := c.list(ctx)
	if err != nil {
		log.Print("relay: cannot refresh previews")
		items = nil
	}
	for _, i := range items {
		p, ok := i.publication()
		if ok && i.ready(p) && c.valid(ctx, p) == nil {
			next[p.Host] = route{p, until}
		}
	}
	r.mu.Lock()
	r.routes = next
	r.mu.Unlock()
}

func (r *relay) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	host := strings.TrimSuffix(strings.ToLower(req.Host), ":443")
	r.mu.RLock()
	s, ok := r.routes[host]
	r.mu.RUnlock()
	if !ok || !time.Now().Before(s.until) || !time.Now().Before(s.Expires) || req.Method == "CONNECT" || req.Header.Get("Upgrade") != "" {
		http.NotFound(w, req)
		return
	}
	// Bound existing requests too. Do not allow upgraded or hijacked streams
	// to outlive a lease. The relay is for HTTP previews only.
	deadline := s.until
	if s.Expires.Before(deadline) {
		deadline = s.Expires
	}
	ctx, cancel := context.WithDeadline(req.Context(), deadline)
	defer cancel()
	proxy := httputil.ReverseProxy{
		Rewrite: func(p *httputil.ProxyRequest) {
			p.SetURL(&url.URL{Scheme: "http", Host: net.JoinHostPort(s.IP, strconv.Itoa(s.Port))})
			p.Out.Host = host
			for k := range p.Out.Header {
				if strings.HasPrefix(strings.ToLower(k), "tailscale-") {
					p.Out.Header.Del(k)
				}
			}
			p.Out.Header.Set("X-Forwarded-Proto", "https")
		},
		Transport: relayTransport,
		ErrorLog:  log.New(io.Discard, "", 0),
	}
	proxy.ServeHTTP(w, req.WithContext(ctx))
}

var relayTransport = &http.Transport{DisableKeepAlives: true}
