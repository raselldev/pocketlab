// A Pocket Server WASM function written in Go (WASI preview 1, CGI style).
//
// Build:  GOOS=wasip1 GOARCH=wasm go build -o main.wasm .
//
// The request arrives as CGI environment variables + stdin; the response is written
// to stdout as CGI headers, a blank line, and the body.
package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
	"unsafe"
)

//go:wasmimport pocket fetch
func pocketFetch(ptr unsafe.Pointer, length uint32) int32

//go:wasmimport pocket fetch_read
func pocketFetchRead(ptr unsafe.Pointer, length uint32) int32

type fetchRequest struct {
	Method  string     `json:"method"`
	URL     string     `json:"url"`
	Headers [][]string `json:"headers,omitempty"`
	Body    string     `json:"body,omitempty"` // base64
}

type fetchResponse struct {
	Status  int        `json:"status"`
	Headers [][]string `json:"headers"`
	Body    string     `json:"body"` // base64
	Error   string     `json:"error"`
}

// fetch performs an outbound HTTP request through the host.
func fetch(req fetchRequest) (fetchResponse, []byte, error) {
	payload, _ := json.Marshal(req)
	n := pocketFetch(unsafe.Pointer(&payload[0]), uint32(len(payload)))
	if n < 0 {
		return fetchResponse{}, nil, fmt.Errorf("pocket.fetch unavailable")
	}
	buf := make([]byte, n)
	if n > 0 {
		pocketFetchRead(unsafe.Pointer(&buf[0]), uint32(n))
	}
	var res fetchResponse
	if err := json.Unmarshal(buf, &res); err != nil {
		return res, nil, err
	}
	if res.Error != "" {
		return res, nil, fmt.Errorf("%s", res.Error)
	}
	body, _ := base64.StdEncoding.DecodeString(res.Body)
	return res, body, nil
}

func main() {
	path := os.Getenv("PATH_INFO")
	method := os.Getenv("REQUEST_METHOD")
	body, _ := io.ReadAll(os.Stdin)

	switch {
	case strings.HasPrefix(path, "/proxy"):
		// Example of an outbound call: GET ?url=…
		target := strings.TrimPrefix(os.Getenv("QUERY_STRING"), "url=")
		if target == "" {
			target = "https://example.com/"
		}
		res, data, err := fetch(fetchRequest{Method: "GET", URL: target})
		if err != nil {
			fmt.Print("Status: 502\r\nContent-Type: text/plain\r\n\r\n", err.Error())
			return
		}
		fmt.Printf("Status: %d\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n", res.Status)
		os.Stdout.Write(data)
	default:
		out, _ := json.Marshal(map[string]any{
			"runtime": "go/wasip1",
			"method":  method,
			"path":    path,
			"query":   os.Getenv("QUERY_STRING"),
			"body":    string(body),
			"greeting": os.Getenv("GREETING"),
		})
		fmt.Print("Content-Type: application/json\r\nX-Powered-By: Go\r\n\r\n")
		os.Stdout.Write(out)
	}
}
