package engine

import (
	"context"
	"encoding/json"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	boxlog "github.com/sagernet/sing-box/log"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tsubasaxgroup "github.com/shiyang1026/TsubasaX/core/internal/group"
)

const testPrewarmOutboundType = "test-prewarm-stub"

type testPrewarmOptions struct {
	ID string `json:"id,omitempty"`
}

type testPrewarmHook struct {
	prewarmFn func(ctx context.Context, tag string) error
}

type testPrewarmOutbound struct {
	outbound.Adapter
	hook *testPrewarmHook
}

var _ tsubasaxgroup.Prewarmer = (*testPrewarmOutbound)(nil)

func (o *testPrewarmOutbound) DialContext(context.Context, string, M.Socksaddr) (net.Conn, error) {
	return nil, net.ErrClosed
}

func (o *testPrewarmOutbound) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, net.ErrClosed
}

func (o *testPrewarmOutbound) Prewarm(ctx context.Context) error {
	if o.hook != nil && o.hook.prewarmFn != nil {
		return o.hook.prewarmFn(ctx, o.Tag())
	}
	return nil
}

func newTestPrewarmPlugin(hook *testPrewarmHook) OutboundPlugin {
	return OutboundPlugin{
		Name: testPrewarmOutboundType,
		Register: func(r *outbound.Registry) {
			outbound.Register[testPrewarmOptions](r, testPrewarmOutboundType, func(_ context.Context, _ adapter.Router, _ boxlog.ContextLogger, tag string, _ testPrewarmOptions) (adapter.Outbound, error) {
				return &testPrewarmOutbound{
					Adapter: outbound.NewAdapter(testPrewarmOutboundType, tag, []string{N.NetworkTCP, N.NetworkUDP}, nil),
					hook:    hook,
				}, nil
			})
		},
	}
}

func buildTestPrewarmConfigJSON(t *testing.T, defaultMode string) []byte {
	t.Helper()
	doc := map[string]any{
		"log": map[string]any{"disabled": true},
		"outbounds": []any{
			map[string]any{
				"type":      "selector",
				"tag":       "默认出口",
				"outbounds": []string{"node-selected", "node-standby", "direct"},
				"default":   "node-selected",
			},
			map[string]any{
				"type": testPrewarmOutboundType,
				"tag":  "node-selected",
			},
			map[string]any{
				"type": testPrewarmOutboundType,
				"tag":  "node-standby",
			},
			map[string]any{
				"type": "direct",
				"tag":  "direct",
			},
		},
		"route": map[string]any{
			"final": "默认出口",
		},
		"experimental": map[string]any{
			"clash_api": map[string]any{
				"default_mode": defaultMode,
			},
		},
	}
	raw, err := json.Marshal(doc)
	require.NoError(t, err)
	return raw
}

func TestAsyncPostStartReclaimTriggersAfterDelayAndCancelsOnClose(t *testing.T) {
	t.Run("triggers reclaim asynchronously after configured delay", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()

		var called atomic.Int32
		inst := &Instance{
			postStartReclaimDelay: 25 * time.Millisecond,
		}
		inst.opWG.Add(1)
		start := time.Now()
		go inst.runAsyncPostStartReclaim(ctx, func() {
			called.Add(1)
		})

		assert.Equal(t, int32(0), called.Load(), "reclaim must not execute synchronously before delay")
		require.Eventually(t, func() bool {
			return called.Load() == 1
		}, 500*time.Millisecond, 5*time.Millisecond)
		assert.GreaterOrEqual(t, time.Since(start), 20*time.Millisecond)
		inst.opWG.Wait()
	})

	t.Run("cancels pending reclaim immediately when context is cancelled by Close", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())

		var called atomic.Int32
		inst := &Instance{
			postStartReclaimDelay: 2 * time.Second,
		}
		inst.opWG.Add(1)
		go inst.runAsyncPostStartReclaim(ctx, func() {
			called.Add(1)
		})

		cancelStart := time.Now()
		cancel()
		inst.opWG.Wait()
		assert.Less(t, time.Since(cancelStart), 200*time.Millisecond)
		assert.Equal(t, int32(0), called.Load(), "cancelled reclaim must not run")
	})

	t.Run("Instance Start schedules low-memory reclaim asynchronously and Close cancels pending timer", func(t *testing.T) {
		if !IsLowMemory() {
			t.Skip("real Instance async post-start reclaim path runs under with_low_memory")
		}
		var reclaimCalls atomic.Int32
		inst, err := New(t.Context(), Options{
			ConfigJSON: buildTestPrewarmConfigJSON(t, "Direct"),
			WorkingDir: t.TempDir(),
			TempDir:    t.TempDir(),
			ExtraOutboundPlugins: []OutboundPlugin{
				newTestPrewarmPlugin(&testPrewarmHook{}),
			},
		})
		require.NoError(t, err)
		inst.postStartReclaimDelay = 2 * time.Second
		inst.postStartReclaim = func() {
			reclaimCalls.Add(1)
		}

		startAt := time.Now()
		require.NoError(t, inst.Start())
		assert.Less(t, time.Since(startAt), 300*time.Millisecond, "Start must not block on post-start reclaim")
		assert.Equal(t, int32(0), reclaimCalls.Load())

		closeAt := time.Now()
		require.NoError(t, inst.Close())
		assert.Less(t, time.Since(closeAt), 300*time.Millisecond, "Close must cancel pending reclaim timer")
		assert.Equal(t, int32(0), reclaimCalls.Load())

		// Second instance with short delay must execute reclaim after Start returns.
		inst2, err := New(t.Context(), Options{
			ConfigJSON: buildTestPrewarmConfigJSON(t, "Direct"),
			WorkingDir: t.TempDir(),
			TempDir:    t.TempDir(),
			ExtraOutboundPlugins: []OutboundPlugin{
				newTestPrewarmPlugin(&testPrewarmHook{}),
			},
		})
		require.NoError(t, err)
		defer func() { _ = inst2.Close() }()
		inst2.postStartReclaimDelay = 30 * time.Millisecond
		inst2.postStartReclaim = func() {
			reclaimCalls.Add(1)
		}
		require.NoError(t, inst2.Start())
		require.Eventually(t, func() bool {
			return reclaimCalls.Load() == 1
		}, time.Second, 10*time.Millisecond)
	})
}

func TestAsyncStartupPrewarmNonBlockingSelectiveDirectSkipAndCloseCancel(t *testing.T) {
	t.Run("prewarms only the active selected node asynchronously without blocking Start", func(t *testing.T) {
		var (
			mu       sync.Mutex
			called   = make(map[string]int)
			started  = make(chan struct{}, 1)
			finished = make(chan struct{}, 1)
		)
		hook := &testPrewarmHook{
			prewarmFn: func(ctx context.Context, tag string) error {
				mu.Lock()
				called[tag]++
				mu.Unlock()
				select {
				case started <- struct{}{}:
				default:
				}
				select {
				case <-time.After(120 * time.Millisecond):
				case <-ctx.Done():
					return ctx.Err()
				}
				select {
				case finished <- struct{}{}:
				default:
				}
				return nil
			},
		}

		inst, err := New(t.Context(), Options{
			ConfigJSON:           buildTestPrewarmConfigJSON(t, "Rule"),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []OutboundPlugin{newTestPrewarmPlugin(hook)},
		})
		require.NoError(t, err)
		defer func() { _ = inst.Close() }()

		startAt := time.Now()
		require.NoError(t, inst.Start())
		assert.Less(t, time.Since(startAt), 100*time.Millisecond, "Start must not wait for 120ms prewarm")

		select {
		case <-started:
		case <-time.After(time.Second):
			t.Fatal("expected async startup prewarm to start")
		}
		select {
		case <-finished:
		case <-time.After(time.Second):
			t.Fatal("expected async startup prewarm to complete")
		}

		mu.Lock()
		assert.Equal(t, 1, called["node-selected"])
		assert.Equal(t, 0, called["node-standby"], "standby unselected outbound must not be prewarmed")
		mu.Unlock()
	})

	t.Run("skips startup prewarm in direct mode", func(t *testing.T) {
		var prewarmCalls atomic.Int32
		hook := &testPrewarmHook{
			prewarmFn: func(context.Context, string) error {
				prewarmCalls.Add(1)
				return nil
			},
		}

		inst, err := New(t.Context(), Options{
			ConfigJSON:           buildTestPrewarmConfigJSON(t, "Direct"),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []OutboundPlugin{newTestPrewarmPlugin(hook)},
		})
		require.NoError(t, err)
		require.NoError(t, inst.Start())

		time.Sleep(60 * time.Millisecond)
		require.NoError(t, inst.Close())
		assert.Equal(t, int32(0), prewarmCalls.Load(), "direct mode must skip startup prewarm")
	})

	t.Run("Close cancels in-flight startup prewarm cleanly without waiting for timeout", func(t *testing.T) {
		entered := make(chan struct{}, 1)
		canceled := make(chan struct{}, 1)
		hook := &testPrewarmHook{
			prewarmFn: func(ctx context.Context, _ string) error {
				select {
				case entered <- struct{}{}:
				default:
				}
				<-ctx.Done()
				select {
				case canceled <- struct{}{}:
				default:
				}
				return ctx.Err()
			},
		}

		inst, err := New(t.Context(), Options{
			ConfigJSON:           buildTestPrewarmConfigJSON(t, "Global"),
			WorkingDir:           t.TempDir(),
			TempDir:              t.TempDir(),
			ExtraOutboundPlugins: []OutboundPlugin{newTestPrewarmPlugin(hook)},
		})
		require.NoError(t, err)
		inst.startupPrewarmTimeout = 5 * time.Second
		require.NoError(t, inst.Start())

		select {
		case <-entered:
		case <-time.After(time.Second):
			t.Fatal("expected prewarm to enter before Close")
		}

		closeAt := time.Now()
		require.NoError(t, inst.Close())
		assert.Less(t, time.Since(closeAt), 500*time.Millisecond, "Close must cancel prewarm immediately")

		select {
		case <-canceled:
		default:
			t.Fatal("expected prewarm context to be cancelled before Close returned")
		}
	})
}
