module github.com/allrealai/oro-proxy/server

go 1.27.3

require (
	github.com/allrealai/oro-proxy/pkg/logging v0.0.0
	github.com/stretchr/testify v1.12.1
	golang.org/x/crypto v0.58.0
	golang.org/x/sys v0.50.0
)

require (
	github.com/lmittmann/tint v1.2.1 // indirect
	go.yaml.in/yaml/v3 v3.0.5 // indirect
)

replace github.com/allrealai/oro-proxy/pkg/logging => ../pkg/logging
