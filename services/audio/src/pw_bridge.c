// PipeWire filter node for stephania-audio (docs/AUDIO.md "Venue audio").
//
// One node with named mono float input and output ports. PipeWire calls
// on_process on its real-time data thread once per graph cycle; the Rust
// callback mixes the cycle in place. Unlinked ports read silence and write
// to scratch memory, so the callback always sees every port. The bridge
// allocates everything up front: nothing on the data thread allocates.
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <pipewire/filter.h>
#include <pipewire/pipewire.h>

#define STEPH_MAX_FRAMES 8192u

typedef void (*steph_process_fn)(void *user, const float *const *in, float *const *out,
                                 uint32_t frames, uint64_t position, uint64_t nsec);

struct port_data { uint32_t unused; };

struct bridge {
	struct pw_main_loop *loop;
	struct pw_filter *filter;
	uint32_t n_in, n_out;
	void **in_ports;
	void **out_ports;
	const float **in_bufs;
	float **out_bufs;
	float *silence;
	float *scratch;
	steph_process_fn process;
	void *user;
	int error;
};

static void on_process(void *data, struct spa_io_position *position) {
	struct bridge *b = data;
	uint32_t frames = position ? (uint32_t)position->clock.duration : 0;
	if (frames == 0) return;
	if (frames > STEPH_MAX_FRAMES) frames = STEPH_MAX_FRAMES;
	for (uint32_t i = 0; i < b->n_in; i++) {
		const float *buf = pw_filter_get_dsp_buffer(b->in_ports[i], frames);
		b->in_bufs[i] = buf ? buf : b->silence;
	}
	for (uint32_t o = 0; o < b->n_out; o++) {
		float *buf = pw_filter_get_dsp_buffer(b->out_ports[o], frames);
		b->out_bufs[o] = buf ? buf : b->scratch + (size_t)o * STEPH_MAX_FRAMES;
	}
	b->process(b->user, b->in_bufs, b->out_bufs, frames,
	           position->clock.position, position->clock.nsec);
}

static void on_state_changed(void *data, enum pw_filter_state old, enum pw_filter_state state,
                             const char *error) {
	struct bridge *b = data;
	(void)old;
	fprintf(stderr, "stephania-audio: filter %s%s%s\n", pw_filter_state_as_string(state),
	        error ? ": " : "", error ? error : "");
	if (state == PW_FILTER_STATE_ERROR) {
		b->error = -EIO;
		pw_main_loop_quit(b->loop);
	}
}

static const struct pw_filter_events filter_events = {
	PW_VERSION_FILTER_EVENTS,
	.state_changed = on_state_changed,
	.process = on_process,
};

static void on_signal(void *data, int signal_number) {
	(void)signal_number;
	pw_main_loop_quit(((struct bridge *)data)->loop);
}

static void *add_port(struct pw_filter *filter, enum pw_direction direction, const char *name) {
	return pw_filter_add_port(filter, direction, PW_FILTER_PORT_FLAG_MAP_BUFFERS,
	                          sizeof(struct port_data),
	                          pw_properties_new(PW_KEY_FORMAT_DSP, "32 bit float mono audio",
	                                            PW_KEY_PORT_NAME, name, NULL),
	                          NULL, 0);
}

// Runs the node until SIGINT/SIGTERM or a fatal filter error. Returns 0 on
// a clean stop, a negative errno otherwise.
int steph_pw_run(const char *node_name, uint32_t quantum,
                 uint32_t n_in, const char *const *in_names,
                 uint32_t n_out, const char *const *out_names,
                 steph_process_fn process, void *user) {
	struct bridge b = {0};
	int rc = 0;
	char latency[32];
	snprintf(latency, sizeof latency, "%u/48000", quantum);

	pw_init(NULL, NULL);
	b.n_in = n_in;
	b.n_out = n_out;
	b.process = process;
	b.user = user;
	b.in_ports = calloc(n_in ? n_in : 1, sizeof *b.in_ports);
	b.out_ports = calloc(n_out ? n_out : 1, sizeof *b.out_ports);
	b.in_bufs = calloc(n_in ? n_in : 1, sizeof *b.in_bufs);
	b.out_bufs = calloc(n_out ? n_out : 1, sizeof *b.out_bufs);
	b.silence = calloc(STEPH_MAX_FRAMES, sizeof(float));
	b.scratch = calloc((size_t)(n_out ? n_out : 1) * STEPH_MAX_FRAMES, sizeof(float));
	b.loop = pw_main_loop_new(NULL);
	if (!b.in_ports || !b.out_ports || !b.in_bufs || !b.out_bufs || !b.silence || !b.scratch || !b.loop) {
		rc = -ENOMEM;
		goto done;
	}
	pw_loop_add_signal(pw_main_loop_get_loop(b.loop), SIGINT, on_signal, &b);
	pw_loop_add_signal(pw_main_loop_get_loop(b.loop), SIGTERM, on_signal, &b);

	b.filter = pw_filter_new_simple(
		pw_main_loop_get_loop(b.loop), node_name,
		pw_properties_new(PW_KEY_MEDIA_TYPE, "Audio", PW_KEY_MEDIA_CATEGORY, "Filter",
		                  PW_KEY_MEDIA_ROLE, "DSP", PW_KEY_NODE_NAME, node_name,
		                  PW_KEY_NODE_LATENCY, latency,
		                  // Never wait for a session manager to link us; the
		                  // engine owns its links (WirePlumber policy is off).
		                  PW_KEY_NODE_AUTOCONNECT, "false",
		                  // Keep running (meters, PA) while nothing is linked.
		                  "node.always-process", "true", NULL),
		&filter_events, &b);
	if (!b.filter) { rc = errno ? -errno : -EIO; goto done; }
	for (uint32_t i = 0; i < n_in; i++) {
		if (!(b.in_ports[i] = add_port(b.filter, PW_DIRECTION_INPUT, in_names[i]))) { rc = -EINVAL; goto done; }
	}
	for (uint32_t o = 0; o < n_out; o++) {
		if (!(b.out_ports[o] = add_port(b.filter, PW_DIRECTION_OUTPUT, out_names[o]))) { rc = -EINVAL; goto done; }
	}
	if ((rc = pw_filter_connect(b.filter, PW_FILTER_FLAG_RT_PROCESS, NULL, 0)) < 0) goto done;
	pw_main_loop_run(b.loop);
	rc = b.error;

done:
	if (b.filter) pw_filter_destroy(b.filter);
	if (b.loop) pw_main_loop_destroy(b.loop);
	free(b.in_ports);
	free(b.out_ports);
	free(b.in_bufs);
	free(b.out_bufs);
	free(b.silence);
	free(b.scratch);
	pw_deinit();
	return rc;
}
