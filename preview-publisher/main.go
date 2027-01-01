package main

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"os"
	"time"
)

func serve(addr string, handler http.Handler) {
	server := http.Server{
		Addr: addr, Handler: handler,
		ReadTimeout: 15 * time.Second, WriteTimeout: 20 * time.Second, IdleTimeout: 30 * time.Second,
		ErrorLog: log.New(io.Discard, "", 0),
	}
	log.Fatal(server.ListenAndServe())
}

func main() {
	c, err := inCluster()
	if err != nil {
		log.Fatal(err)
	}

	if len(os.Args) == 1 {
		serve(":8080", c.relay())
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var input struct {
		Service, Name string
		Port, Hours   int
		Approved      publication
	}
	if err = json.NewDecoder(io.LimitReader(os.Stdin, 8192)).Decode(&input); err != nil {
		log.Fatal(err)
	}
	var output any
	switch os.Args[1] {
	case "prepare":
		output, err = c.prepare(ctx, input.Service, input.Port, input.Hours)
	case "create":
		err = c.create(ctx, input.Approved)
	case "list":
		output, err = c.previews(ctx)
	case "revoke":
		err = c.revoke(ctx, input.Name)
	case "reap":
		c.reap(ctx)
	default:
		log.Fatal("unknown operation")
	}
	if err != nil {
		log.Fatal(err)
	}
	if err = json.NewEncoder(os.Stdout).Encode(output); err != nil {
		log.Fatal(err)
	}
}
