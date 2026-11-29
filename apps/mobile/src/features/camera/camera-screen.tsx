// Send this phone's camera(s) to the Stephania device (docs/PHONE.md; DESIGN.md §6
// Camera). Renders CameraSession state only; capture, encoding and
// transport are native. The only screen that turns with the phone: in
// landscape the previews take the left and the controls a column on the
// right. Each preview can be rotated by hand (./rotation.ts).
import * as Haptics from 'expo-haptics';
import {router} from 'expo-router';
import {useEffect, useState, type ReactNode} from 'react';
import {Pressable, StyleSheet, useWindowDimensions, View, type LayoutChangeEvent} from 'react-native';
import NativeCamera, {CameraPreview, type CameraMode, type CameraRole} from '@modules/stephania-camera';
import {DeviceGate, useDeviceClient, type DeviceClient} from '@/shared/device';
import {ButtonRow, DestructiveButton, Footnote, Icon, IconButton, LiveBadge, Mono, Notice, PrimaryButton, Screen, SecondaryButton, Segmented, StatusChip, type IconName, type Tone} from '@/shared/ui';
import {bestDual} from './plan';
import {AUTO, loadRotations, nextRotation, saveRotations, type Rotations} from './rotation';
import type {Snapshot} from './session';
import {useCameraSession, useElapsed} from './use-camera-session';

const STATUS: Record<Snapshot['state'], {label: string; tone: Tone; icon: IconName}> = {
  idle: {label: 'Ready', tone: 'neutral', icon: 'camera'},
  starting: {label: 'Opening camera', tone: 'info', icon: 'camera'},
  connecting: {label: 'Connecting', tone: 'info', icon: 'refresh'},
  live: {label: 'Live', tone: 'live', icon: 'broadcast'},
  reconnecting: {label: 'Reconnecting', tone: 'warning', icon: 'refresh'},
  busy: {label: 'Another phone is connected', tone: 'warning', icon: 'warning'},
  paused: {label: 'Paused', tone: 'neutral', icon: 'stop'},
  error: {label: 'Stopped', tone: 'neutral', icon: 'stop'},
};

const THERMAL: Record<Snapshot['thermal'], string | null> = {
  nominal: null,
  fair: 'Warm · quality slightly reduced',
  serious: 'Hot · quality reduced',
  critical: 'Very hot · quality at minimum',
};

const ROLE: Record<CameraRole, {label: string; icon: IconName}> = {
  rear: {label: 'Rear camera', icon: 'camera'},
  front: {label: 'Front camera', icon: 'selfie'},
};

export function CameraScreen({deviceId}: {deviceId: string}) {
  const handle = useDeviceClient(deviceId);
  return <DeviceGate handle={handle}>{handle.state === 'ready' && <Camera client={handle.client} />}</DeviceGate>;
}

/** Per-camera rotation, restored from this phone and applied to the native capture. */
function useRotations(): [Rotations, (role: CameraRole) => void, (role: CameraRole) => void] {
  const [rotations, setRotations] = useState<Rotations>(AUTO);
  useEffect(() => {
    let alive = true;
    void loadRotations().then(r => {
      if (!alive) return;
      setRotations(r);
      (Object.keys(r) as CameraRole[]).forEach(role => NativeCamera.setRotation(role, r[role]));
    });
    return () => { alive = false; };
  }, []);
  const change = (role: CameraRole, next: Rotations[CameraRole]) => {
    void Haptics.selectionAsync();
    NativeCamera.setRotation(role, next);
    setRotations(r => {
      const updated = {...r, [role]: next};
      void saveRotations(updated).catch(() => undefined);
      return updated;
    });
  };
  return [
    rotations,
    role => change(role, nextRotation(role, rotations[role], NativeCamera.rotation(role))),
    role => change(role, null),
  ];
}

/** Largest 16:9 box inside `w`×`h`. */
function fit169(w: number, h: number) {
  return w / h > 16 / 9 ? {width: (h * 16) / 9, height: h} : {width: w, height: (w * 9) / 16};
}

function Camera({client}: {client: DeviceClient}) {
  const [mode, setMode] = useState<CameraMode>('rear');
  const {session, snap, caps} = useCameraSession(client, mode);
  const [rotations, rotate, resetRotation] = useRotations();
  const window = useWindowDimensions();
  const landscape = window.width > window.height;
  const [area, setArea] = useState({width: 0, height: 0});
  const state = snap?.state ?? 'idle';
  const sending = !['idle', 'busy', 'error'].includes(state);
  const shownMode = sending ? snap!.mode : mode;
  const roles: CameraRole[] = shownMode === 'dual' ? ['rear', 'front'] : [shownMode];
  const dual = caps ? bestDual(caps) : null;

  // Elapsed time since the session went live.
  const [liveSince, setLiveSince] = useState<number | null>(null);
  useEffect(() => {
    if (state === 'live') {
      setLiveSince(t => {
        if (t === null) void Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
        return t ?? Date.now();
      });
    } else if (!sending) setLiveSince(null);
  }, [state, sending]);
  const elapsed = useElapsed(liveSince);

  const status = STATUS[state];
  const thermal = snap ? THERMAL[snap.thermal] : null;
  const message = snap?.message
    || (state === 'live' && snap?.degraded ? 'Front camera paused to protect the phone. It comes back when the phone cools down.' : '');

  const footer = <Footer state={state} sending={sending} onStart={() => void session?.start(mode)} onStop={() => void session?.stop()}
    onTakeOver={() => { void Haptics.notificationAsync(Haptics.NotificationFeedbackType.Warning); void session?.takeOver(); }}
    onCancel={() => void session?.stop()} ready={!!session} />;

  // Landscape: previews side by side, each the largest 16:9 box in its half.
  const gap = 12;
  const box = (i: number) => {
    if (!landscape || area.width === 0) return undefined;
    if (roles.length === 1) return fit169(area.width, area.height);
    return i === 0 ? fit169(area.width * 0.62 - gap / 2, area.height) : fit169(area.width * 0.38 - gap / 2, area.height);
  };
  const previews = (
    <View className={landscape ? 'flex-1 flex-row items-center justify-center' : 'flex-1 justify-center'} style={{gap}}
      onLayout={(e: LayoutChangeEvent) => setArea({width: e.nativeEvent.layout.width, height: e.nativeEvent.layout.height})}>
      {roles.map((role, i) => (
        <Preview key={role} role={role} style={box(i)}
          className={landscape ? '' : `aspect-video ${roles.length === 2 && i === 1 ? 'w-[62%] self-end' : 'w-full'}`}
          available={!!caps?.roles.includes(role)} rotation={rotations[role]}
          onRotate={() => rotate(role)} onAuto={() => resetRotation(role)}
          paused={sending && !!snap?.degraded && role === 'front'} />
      ))}
    </View>
  );

  const controls: ReactNode = (
    <View className="gap-2">
      <Segmented label="Cameras" value={shownMode} onChange={setMode} locked={sending}>
        <Segmented.Item value="rear" label="Rear camera" icon="camera" unavailable={caps ? !caps.roles.includes('rear') : true} />
        <Segmented.Item value="front" label="Front camera" icon="selfie" unavailable={caps ? !caps.roles.includes('front') : true} />
        <Segmented.Item value="dual" label="Both cameras" icon="bothCameras" unavailable={!dual} />
      </Segmented>
      {caps && !dual
        ? <Footnote className="text-center">One camera at a time on this phone</Footnote>
        : <Mono tone="secondary" className="text-center" accessibilityLabel={dual ? `Both cameras up to ${dual}` : undefined}>{dual ? dual.replace('+', ' + ') : ' '}</Mono>}
      {message !== '' && <Notice tone={state === 'error' ? 'warning' : 'neutral'}>{message}</Notice>}
    </View>
  );

  const top = (
    <View className="min-h-11 flex-row items-center justify-between">
      <IconButton icon={'close'} label="Close" onPress={() => router.back()} />
      {state === 'live' ? <LiveBadge elapsed={elapsed} />
        : <StatusChip tone={status.tone} icon={status.icon} label={status.label} value={state === 'reconnecting' && snap ? `${snap.attempt}` : undefined} />}
      <View className="w-11" />
    </View>
  );

  if (landscape) {
    return (
      <Screen>
        <View className="flex-1 flex-row gap-4">
          {previews}
          <View className="w-[300px] gap-3">
            {top}
            {thermal && <Notice tone="warning" icon={'thermometer'}>{thermal}</Notice>}
            <View className="flex-1 justify-center">{controls}</View>
            {footer}
          </View>
        </View>
      </Screen>
    );
  }
  return (
    <Screen footer={footer}>
      {top}
      {thermal && <Notice tone="warning" icon={'thermometer'}>{thermal}</Notice>}
      {previews}
      {controls}
    </Screen>
  );
}

/**
 * One camera's preview: the frames exactly as sent (fitted, so a portrait
 * rotation shows whole), its label with the rotation, and the rotate button.
 * "Auto" appears once a rotation is fixed and returns it to following the phone.
 */
function Preview({role, available, rotation, onRotate, onAuto, paused, className, style}: {
  role: CameraRole; available: boolean; rotation: Rotations[CameraRole]; onRotate(): void; onAuto(): void; paused: boolean;
  className: string; style?: {width: number; height: number};
}) {
  const name = ROLE[role].label;
  return (
    <View className={`items-center justify-center overflow-hidden rounded-card bg-video ${className}`} style={style}>
      {available
        ? <CameraPreview camera={role} mirrored={role === 'front'} style={StyleSheet.absoluteFill} />
        : <Icon name={ROLE[role].icon} size={36} color="tertiary" />}
      <View className="absolute bottom-2.5 left-2.5 h-[30px] flex-row items-center gap-1.5 rounded-[9px] bg-black/60 px-[7px]"
        accessible accessibilityLabel={`${name}${rotation === null ? ', automatic rotation' : `, rotated ${rotation} degrees`}${paused ? ', paused' : ''}`}>
        <Icon name={ROLE[role].icon} size={17} color="white" />
        {rotation !== null && <Mono className="text-white">{rotation}°</Mono>}
        {paused && <Icon name="stop" size={13} color="warning" />}
      </View>
      {available && (
        <View className="absolute right-2.5 top-2.5 flex-row items-center gap-2">
          {rotation !== null && (
            <Pressable accessibilityRole="button" accessibilityLabel={`${name}: rotate automatically`} onPress={onAuto} hitSlop={6}
              className="h-[30px] justify-center rounded-[9px] bg-black/60 px-2.5">
              <Mono className="text-white">Auto</Mono>
            </Pressable>
          )}
          <Pressable accessibilityRole="button" accessibilityLabel={`Rotate ${name.toLowerCase()} a quarter turn`} onPress={onRotate} hitSlop={6}
            className="h-[30px] w-[30px] items-center justify-center rounded-[9px] bg-black/60">
            <Icon name="rotate" size={17} color="white" />
          </Pressable>
        </View>
      )}
    </View>
  );
}

/** Bottom action: Go live / Stop sending, or the take-over choice when busy. */
function Footer({state, sending, ready, onStart, onStop, onTakeOver, onCancel}: {
  state: Snapshot['state']; sending: boolean; ready: boolean;
  onStart(): void; onStop(): void; onTakeOver(): void; onCancel(): void;
}) {
  if (state === 'busy') {
    return (
      <View className="gap-3 rounded-card bg-surface p-4">
        <Notice tone="warning">Another phone is sending. Taking over disconnects it.</Notice>
        <ButtonRow>
          <SecondaryButton title="Cancel" onPress={onCancel} />
          <PrimaryButton title="Take over" icon="camera" onPress={onTakeOver} />
        </ButtonRow>
      </View>
    );
  }
  return sending
    ? <DestructiveButton title="Stop" icon="stop" accessibilityLabel="Stop sending" onPress={onStop} />
    : <PrimaryButton title="Go live" icon={'broadcast'} disabled={!ready} onPress={onStart} />;
}
