package main

import (
	"context"
	"fmt"
	"sync"
	"time"
)

const transferStopKey = "_transferStop"

var activeTransferStops sync.Map

type transferStop struct {
	id                string
	ctx               context.Context
	cancel            context.CancelFunc
	mu                sync.Mutex
	latest            map[string]interface{}
	commitUnconfirmed bool
}

func runTransfer(req request, direction string) (map[string]interface{}, error) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	id := fmt.Sprintf("%s-%d", direction, time.Now().UnixNano())
	count := len(asStringSlice(req.Params["keys"]))
	label := fmt.Sprintf("Download %d object(s)", count)
	if direction == "upload" {
		count = len(asStringSlice(req.Params["filePaths"]))
		label = fmt.Sprintf("Upload %d file(s)", count)
	}
	stop := &transferStop{id: id, ctx: ctx, cancel: cancel}
	req.Params[transferStopKey] = stop
	activeTransferStops.Store(id, stop)
	defer activeTransferStops.Delete(id)
	reportTransfer(req.Params, buildTransferJob(id, label, direction, 0, "queued",
		0, 0, "", "", count, 0, nil, nil, nil, false, false, true, nil))
	result, err := dispatchRequest(req)
	if err != nil && ctx.Err() != nil {
		if stop.commitUnconfirmed {
			return stop.snapshot("unknown", "The final write or cleanup could not be confirmed. Inspect the destination before retrying."), nil
		}
		return stop.snapshot("cancelled", "Transfer cancelled. Completed items are retained."), nil
	}
	return result, err
}

func cancelActiveTransfer(params map[string]interface{}) (map[string]interface{}, error) {
	value, ok := activeTransferStops.Load(asString(params["jobId"]))
	if !ok {
		return nil, &sidecarError{Code: "invalid_config", Message: "This transfer is no longer active."}
	}
	stop := value.(*transferStop)
	stop.cancel()
	return stop.snapshot("cancelling", "Stopping transfer and cleaning up partial work."), nil
}

func (s *transferStop) snapshot(status, line string) map[string]interface{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	job := make(map[string]interface{}, len(s.latest))
	for k, v := range s.latest {
		job[k] = v
	}
	job["status"], job["canCancel"] = status, false
	job["outputLines"] = []string{line}
	return job
}

func reportTransfer(params map[string]interface{}, job map[string]interface{}) {
	if stop, ok := params[transferStopKey].(*transferStop); ok {
		stop.mu.Lock()
		stop.latest = job
		stop.mu.Unlock()
	}
	emitTransferEvent(job)
}

func transferContext(params map[string]interface{}, ctx context.Context) context.Context {
	if stop, ok := params[transferStopKey].(*transferStop); ok {
		return context.WithValue(stop.ctx, transferStopContextKey{}, stop)
	}
	return ctx
}

type transferStopContextKey struct{}

// Finish a write that can publish an object even if the user requests a stop
// while the service is committing it. Abort or stop before the next write.
func commitTransfer[T any](ctx context.Context, call func(context.Context) (T, error)) (T, error) {
	if err := ctx.Err(); err != nil {
		var zero T
		return zero, err
	}
	result, err := call(context.WithoutCancel(ctx))
	if err != nil {
		markUnconfirmedTransfer(ctx)
	}
	return result, err
}

func markUnconfirmedTransfer(ctx context.Context) {
	if stop, ok := ctx.Value(transferStopContextKey{}).(*transferStop); ok {
		stop.commitUnconfirmed = true
	}
}

func transferID(params map[string]interface{}, direction string) string {
	if stop, ok := params[transferStopKey].(*transferStop); ok {
		return stop.id
	}
	return fmt.Sprintf("%s-%d", direction, time.Now().UnixNano())
}
