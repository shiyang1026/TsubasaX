module github.com/allrealai/oro-proxy/server

go 1.24

require github.com/allrealai/oro-proxy/pkg/logging v0.0.0

require github.com/lmittmann/tint v1.2.1 // indirect

replace github.com/allrealai/oro-proxy/pkg/logging => ../pkg/logging
