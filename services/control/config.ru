require_relative "app"
# Watch the engine from boot, not only while an event stream is open: the
# audio configuration and a stream the operator wants live are re-applied
# when the engine restarts (docs/IPC.md, "Restart reconciliation").
Control.poller.start
run Control
