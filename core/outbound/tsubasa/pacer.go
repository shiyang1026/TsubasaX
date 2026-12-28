package tsubasa

import (
	"math"
	"net"
	"os"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"time"

	"github.com/shiyang1026/TsubasaX/core/engine"
)

const (
	uploadPacerNominalBudgetBytes  = 6 << 20
	uploadPacerMinRTT              = 20 * time.Millisecond
	uploadPacerFallbackRTT         = 120 * time.Millisecond
	uploadPacerMaxRTT              = 2 * time.Second
	uploadPacerBurstBytes          = 256 << 10
	uploadPacerWriteChunk          = 32 << 10
	uploadPacerSampleInterval      = 25 * time.Millisecond
	uploadPacerMaxDebtWait         = 100 * time.Millisecond
	uploadPacerBackoffSlice        = 20 * time.Millisecond
	uploadPacerMidReclaimCooldown  = 5 * time.Second
	uploadPacerHighReclaimCooldown = 3 * time.Second

	// Offsets above GOMEMLIMIT (26 MiB on 50 MiB iOS NE) target total process phys_footprint:
	// 34 MiB soft (full rate), 38 MiB mid (0.50x + 5s async reclaim), 41 MiB high (0.15x brake +
	// 3s async reclaim, engaging right below sing-box oom-killer's 42 MiB ResetNetwork cliff
	// without throttling normal 33-37 MiB speedtest traffic).
	uploadPacerSoftOffsetBytes uint64 = 8 << 20
	uploadPacerMidOffsetBytes  uint64 = 12 << 20
	uploadPacerHighOffsetBytes uint64 = 15 << 20

	uploadPacerMidScale  = 0.50
	uploadPacerHighScale = 0.15
)

type uploadPacerConfig struct {
	nominalBudgetBytes float64
	burstBytes         float64
	softMemBytes       uint64
	midMemBytes        uint64
	highMemBytes       uint64
	sampleInterval     time.Duration
	now                func() time.Time
	rttProvider        func() time.Duration
	memProvider        func() uint64
	memLimitProvider   func() int64
	reclaimFn          func()
}

// uploadPacer bounds aggregate upload rate across all active streams in low-memory mode.
// Upstream tsubasa/internal/stream retains every un-settled packet in c.stripes up to the
// server's 32 MiB connPeerMax; pacing by M_tx/(2*RTT) with closed-loop memory scaling
// prevents high-RTT multi-stream uploads from hitting the 50 MiB iOS Jetsam ceiling while
// preserving forward progress (no hard-pause starvation).
type uploadPacer struct {
	cfg uploadPacerConfig

	mu          sync.Mutex
	tokens      float64
	lastRefill  time.Time
	lastSample  time.Time
	cachedRTT   time.Duration
	cachedMem   uint64
	cachedLimit int64
	lastReclaim time.Time
	reclaiming  atomic.Bool
}

func newUploadPacer(cfg uploadPacerConfig) *uploadPacer {
	if cfg.nominalBudgetBytes <= 0 {
		cfg.nominalBudgetBytes = uploadPacerNominalBudgetBytes
	}
	if cfg.burstBytes <= 0 {
		cfg.burstBytes = uploadPacerBurstBytes
	}
	if cfg.sampleInterval <= 0 {
		cfg.sampleInterval = uploadPacerSampleInterval
	}
	if cfg.now == nil {
		cfg.now = time.Now
	}
	if cfg.memLimitProvider == nil {
		cfg.memLimitProvider = func() int64 { return debug.SetMemoryLimit(-1) }
	}
	now := cfg.now()
	return &uploadPacer{
		cfg:        cfg,
		tokens:     cfg.burstBytes,
		lastRefill: now,
		cachedRTT:  uploadPacerFallbackRTT,
	}
}

func (p *uploadPacer) sampleLocked(now time.Time) (time.Duration, uint64, int64) {
	if p.lastSample.IsZero() || now.Sub(p.lastSample) >= p.cfg.sampleInterval {
		p.lastSample = now
		if p.cfg.rttProvider != nil {
			if rtt := p.cfg.rttProvider(); rtt > 0 {
				p.cachedRTT = rtt
			} else {
				p.cachedRTT = uploadPacerFallbackRTT
			}
		}
		if p.cfg.memProvider != nil {
			p.cachedMem = p.cfg.memProvider()
		}
		if p.cfg.memLimitProvider != nil {
			p.cachedLimit = p.cfg.memLimitProvider()
		}
	}
	return p.cachedRTT, p.cachedMem, p.cachedLimit
}

func (p *uploadPacer) watermarks(memLimit int64) (soft, mid, high uint64, enabled bool) {
	if p.cfg.softMemBytes > 0 && p.cfg.midMemBytes > p.cfg.softMemBytes && p.cfg.highMemBytes >= p.cfg.midMemBytes {
		return p.cfg.softMemBytes, p.cfg.midMemBytes, p.cfg.highMemBytes, true
	}
	if memLimit <= 0 || memLimit == math.MaxInt64 {
		return 0, 0, 0, false
	}
	base := uint64(memLimit)
	return base + uploadPacerSoftOffsetBytes, base + uploadPacerMidOffsetBytes, base + uploadPacerHighOffsetBytes, true
}

func (p *uploadPacer) rateBytesPerSec(rtt time.Duration, memBytes uint64, memLimit int64) (rate float64, reclaimCooldown time.Duration) {
	if rtt <= 0 {
		rtt = uploadPacerFallbackRTT
	}
	rtt = min(max(rtt, uploadPacerMinRTT), uploadPacerMaxRTT)

	scale := 1.0
	if soft, mid, high, ok := p.watermarks(memLimit); ok {
		switch {
		case memBytes >= high:
			scale = uploadPacerHighScale
			reclaimCooldown = uploadPacerHighReclaimCooldown
		case memBytes >= mid:
			frac := float64(memBytes-mid) / float64(high-mid)
			scale = uploadPacerMidScale - (uploadPacerMidScale-uploadPacerHighScale)*frac
			reclaimCooldown = uploadPacerMidReclaimCooldown
		case memBytes > soft:
			frac := float64(memBytes-soft) / float64(mid-soft)
			scale = 1.0 - (1.0-uploadPacerMidScale)*frac
		}
	}
	budget := p.cfg.nominalBudgetBytes * scale
	return budget / (2.0 * rtt.Seconds()), reclaimCooldown
}

func (p *uploadPacer) triggerReclaimIfDue(now time.Time, cooldown time.Duration) {
	if cooldown <= 0 {
		return
	}
	if !p.lastReclaim.IsZero() && now.Sub(p.lastReclaim) < cooldown {
		return
	}
	if !p.reclaiming.CompareAndSwap(false, true) {
		return
	}
	p.lastReclaim = now
	reclaimFn := p.cfg.reclaimFn
	go func() {
		defer p.reclaiming.Store(false)
		if reclaimFn != nil {
			reclaimFn()
			return
		}
		engine.ReclaimOSMemory(cooldown)
	}()
}

// acquire waits until n bytes are permitted to be written, returning nil when granted
// or net.ErrClosed / os.ErrDeadlineExceeded if interrupted while waiting.
func (p *uploadPacer) acquire(
	n int,
	deadlineFn func() time.Time,
	dlNotify <-chan struct{},
	closedCh <-chan struct{},
	sessDone <-chan struct{},
) error {
	if n <= 0 {
		return nil
	}
	for {
		select {
		case <-closedCh:
			return net.ErrClosed
		case <-sessDone:
			return nil
		default:
		}

		now := p.cfg.now()
		if deadlineFn != nil {
			if dl := deadlineFn(); !dl.IsZero() && !now.Before(dl) {
				return os.ErrDeadlineExceeded
			}
		}

		p.mu.Lock()
		rtt, memBytes, memLimit := p.sampleLocked(now)
		rate, reclaimCooldown := p.rateBytesPerSec(rtt, memBytes, memLimit)
		if reclaimCooldown > 0 {
			p.triggerReclaimIfDue(now, reclaimCooldown)
		}
		if dt := now.Sub(p.lastRefill).Seconds(); dt > 0 {
			p.tokens = min(p.cfg.burstBytes, p.tokens+dt*rate)
			p.lastRefill = now
		}

		if p.tokens < 0 && time.Duration((-p.tokens)/rate*float64(time.Second)) >= uploadPacerMaxDebtWait {
			p.mu.Unlock()
			if interrupted, err := p.sleepInterruptible(uploadPacerBackoffSlice, deadlineFn, dlNotify, closedCh, sessDone); err != nil {
				return err
			} else if interrupted {
				return nil
			}
			continue
		}

		p.tokens -= float64(n)
		var wait time.Duration
		if p.tokens < 0 {
			wait = time.Duration((-p.tokens) / rate * float64(time.Second))
		}
		p.mu.Unlock()

		if wait <= 0 {
			return nil
		}
		interrupted, err := p.sleepInterruptible(wait, deadlineFn, dlNotify, closedCh, sessDone)
		if err != nil {
			p.refund(n)
			return err
		}
		if interrupted {
			p.refund(n)
			return nil
		}
		return nil
	}
}

func (p *uploadPacer) refund(n int) {
	p.mu.Lock()
	p.tokens = min(p.cfg.burstBytes, p.tokens+float64(n))
	p.mu.Unlock()
}

// sleepInterruptible waits up to wait duration, re-evaluating dynamically when dlNotify fires.
// Returns (true, nil) when woken early by sessDone so the caller can refund tokens and proceed.
func (p *uploadPacer) sleepInterruptible(
	wait time.Duration,
	deadlineFn func() time.Time,
	dlNotify <-chan struct{},
	closedCh <-chan struct{},
	sessDone <-chan struct{},
) (sessInterrupted bool, err error) {
	target := p.cfg.now().Add(wait)
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()

	for {
		now := p.cfg.now()
		remaining := target.Sub(now)
		if remaining <= 0 {
			return false, nil
		}

		var deadlineHit bool
		if deadlineFn != nil {
			if dl := deadlineFn(); !dl.IsZero() {
				dlRemain := dl.Sub(now)
				if dlRemain <= 0 {
					return false, os.ErrDeadlineExceeded
				}
				if dlRemain < remaining {
					remaining = dlRemain
					deadlineHit = true
				}
			}
		}

		if timer == nil {
			timer = time.NewTimer(remaining)
		} else {
			timer.Reset(remaining)
		}
		select {
		case <-timer.C:
			if deadlineHit {
				return false, os.ErrDeadlineExceeded
			}
			return false, nil
		case <-dlNotify:
			timer.Stop()
		case <-closedCh:
			return false, net.ErrClosed
		case <-sessDone:
			return true, nil
		}
	}
}
