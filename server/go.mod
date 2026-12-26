module github.com/shiyang1026/TsubasaX/server

go 1.27.5

require (
	github.com/anytls/sing-anytls v0.0.11
	github.com/sagernet/sing v0.9.7-0.20261215065025-7151e5119da6
	github.com/shiyang1026/TsubasaX/pkg/logging v0.0.0
	github.com/stretchr/testify v1.12.1
	go.yaml.in/yaml/v3 v3.0.5
	golang.org/x/crypto v0.58.0
	golang.org/x/sys v0.50.0
)

require github.com/lmittmann/tint v1.2.1 // indirect

replace (
	github.com/anytls/sing-anytls => ../third_party/sing-anytls
	github.com/shiyang1026/TsubasaX/pkg/logging => ../pkg/logging
)
