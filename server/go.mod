module github.com/shiyang1026/TsubasaX/server

go 1.27.3

require (
	github.com/shiyang1026/TsubasaX/pkg/logging v0.0.0
	github.com/stretchr/testify v1.12.1
	go.yaml.in/yaml/v3 v3.0.5
	golang.org/x/crypto v0.58.0
	golang.org/x/sys v0.50.0
)

require github.com/lmittmann/tint v1.2.1 // indirect

replace github.com/shiyang1026/TsubasaX/pkg/logging => ../pkg/logging
