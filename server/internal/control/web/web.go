package web

import (
	"bytes"
	"embed"
	"fmt"
	"html/template"
	"io/fs"
	"net/http"
)

//go:embed assets/index.html assets/app.css assets/app.js assets/logo.svg
var embeddedAssets embed.FS

type PageData struct {
	Version string
}

type Handler struct {
	indexHTML []byte
	static    http.Handler
}

func NewHandler(version string) (*Handler, error) {
	if version == "" {
		version = "dev"
	}
	subFS, err := fs.Sub(embeddedAssets, "assets")
	if err != nil {
		return nil, fmt.Errorf("load embedded web assets: %w", err)
	}
	tmpl, err := template.ParseFS(subFS, "index.html")
	if err != nil {
		return nil, fmt.Errorf("parse web index template: %w", err)
	}
	var buf bytes.Buffer
	if err := tmpl.Execute(&buf, PageData{Version: version}); err != nil {
		return nil, fmt.Errorf("render web index template: %w", err)
	}
	return &Handler{
		indexHTML: buf.Bytes(),
		static:    http.FileServer(http.FS(subFS)),
	}, nil
}

func (h *Handler) ServeIndex(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(h.indexHTML)
}

func (h *Handler) ServeAsset(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "public, max-age=3600")
	http.StripPrefix("/assets/", h.static).ServeHTTP(w, r)
}
