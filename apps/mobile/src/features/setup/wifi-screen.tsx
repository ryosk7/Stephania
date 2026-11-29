// The device's Wi-Fi, over Bluetooth, in two places:
// - Setup, Wi-Fi step (skipped when the device is already online): joining
//   issues LAN access and opens Control. No password is sent until the
//   person has confirmed the device by counting its LED blinks in the setup
//   sheet (contracts/ble-protocol.md, "Device identity"): Bluetooth alone
//   cannot prove that the device answering is the one in front of them.
// - Wi-Fi settings of a device this phone owns (WifiSettingsScreen): works
//   while the device is offline. The owner key proves the device (only the
//   real one can use it), and after the join the phone asks it for its new
//   URLs (management.urls) instead of enrolling again.
// The list is what the *device* sees, strongest first: the phone's own
// Wi-Fi is not read, so the app needs no location permission.
// The device lists each name once per security type. An open network that
// shares its name with a secured one may be an impostor: it cannot be
// picked here, and the device refuses it too (`weaker_security`).
import {router} from 'expo-router';
import {useCallback, useEffect, useState} from 'react';
import {ActivityIndicator, View} from 'react-native';
import {disconnect} from './ble/manager';
import type {ScanNetwork} from '@stephania/provisioning-client';
import {enrolledDevices, updateEnrollmentUrls} from '@/shared/device';
import {Field, Footnote, Icon, IconButton, List, Notice, PrimaryButton, Screen, SectionHeading, Sheet, StatusView, TopBar, useColor} from '@/shared/ui';
import {describeSetupError} from './errors';
import {finishSetup, openAsOwner} from './flow';
import {openTwin, securityLabel, supported} from './networks';
import {activeSession, setActive, type ActiveSetup} from './state';

const bars = (rssi: number): 'signal0' | 'signal1' | 'signal2' | 'signal3' => (rssi > -60 ? 'signal3' : rssi > -72 ? 'signal2' : rssi > -82 ? 'signal1' : 'signal0');

/** Setup route: the session the setup sheet opened, once the blink code is confirmed. */
export function WifiScreen() {
  const active = activeSession();
  if (!active || !active.identityConfirmed) {
    return <Screen header={<TopBar onBack={() => router.back()} />}>
      <StatusView icon="bluetooth" tone="warning" title="Not connected" body="Open Stephania Connect next to the device to set it up.">
        <PrimaryButton title="Home" icon="bluetooth" onPress={() => router.replace('/')} />
      </StatusView>
    </Screen>;
  }
  return <WifiPicker active={active} note="This phone is the owner, confirmed by the blink code" lanHint
    onJoined={async setBusy => {
      setBusy('Setting up secure access');
      const id = await finishSetup();
      router.replace({pathname: '/device/[id]', params: {id}});
    }} />;
}

type Opening = {kind: 'opening'} | {kind: 'ready'; active: ActiveSetup} | {kind: 'error'; message: string};

/**
 * Wi-Fi settings of a device this phone owns: another network, or the same
 * one again with a new password. Over Bluetooth, so it also brings back a
 * device that is offline.
 */
export function WifiSettingsScreen({deviceId}: {deviceId: string}) {
  const [opening, setOpening] = useState<Opening>({kind: 'opening'});
  const [attempt, setAttempt] = useState(0);
  const spinner = useColor('secondary');
  useEffect(() => {
    let alive = true;
    setOpening({kind: 'opening'});
    void (async () => {
      try {
        const name = (await enrolledDevices()).find(d => d.deviceId === deviceId)?.name ?? 'Stephania';
        const active = await openAsOwner(deviceId, name);
        if (!alive) { await disconnect(deviceId); return; }
        setActive(active);
        setOpening({kind: 'ready', active});
      } catch (e) {
        if (alive) setOpening({kind: 'error', message: describeSetupError(e)});
      }
    })();
    return () => { alive = false; setActive(undefined); void disconnect(deviceId); };
  }, [deviceId, attempt]);

  if (opening.kind === 'opening') {
    return <Screen header={<TopBar onBack={() => router.back()} />}>
      <StatusView icon="bluetooth" title="Connecting over Bluetooth" body="Keep this phone next to the Stephania device.">
        <ActivityIndicator color={spinner} />
      </StatusView>
    </Screen>;
  }
  if (opening.kind === 'error') {
    return <Screen header={<TopBar onBack={() => router.back()} />}>
      <StatusView icon="bluetooth" tone="warning" title="Could not connect" body={opening.message}>
        <PrimaryButton title="Try again" icon="refresh" onPress={() => setAttempt(a => a + 1)} />
      </StatusView>
    </Screen>;
  }
  const {active} = opening;
  return <WifiPicker active={active} note="Over Bluetooth, so this works while the device is offline"
    onJoined={async setBusy => {
      // The device certifies its new address first (management.urls waits
      // for it), so the phone gets a URL that works on this network.
      setBusy('Getting its new address');
      await updateEnrollmentUrls(deviceId, await active.session.currentUrls());
      router.back();
    }} />;
}

/** The device's scan, the password sheet and the join; `onJoined` runs after the device reports CONNECTED. */
function WifiPicker({active, note, lanHint = false, onJoined}: {
  active: ActiveSetup; note: string; lanHint?: boolean; onJoined(setBusy: (label: string) => void): Promise<void>;
}) {
  const [networks, setNetworks] = useState<ScanNetwork[] | null>(null);
  const [picked, setPicked] = useState<ScanNetwork>();
  const [psk, setPsk] = useState('');
  const [busy, setBusy] = useState('');
  const [error, setError] = useState('');
  const [scanError, setScanError] = useState('');
  const spinner = useColor('secondary');

  const scan = useCallback(async () => {
    setNetworks(null); setScanError('');
    try {
      setNetworks([...(await active.session.scan())].sort((a, b) => Number(supported(b)) - Number(supported(a)) || b.rssi - a.rssi));
    } catch (e) { setNetworks([]); setScanError(describeSetupError(e)); }
  }, [active]);
  useEffect(() => { void scan(); }, [scan]);

  async function join() {
    if (!picked) return;
    setError('');
    try {
      setBusy(`Joining ${picked.ssid}`);
      const state = await active.session.configureWifi(
        picked.security === 'open' ? {ssid: picked.ssid, security: 'open'} : {ssid: picked.ssid, security: 'wpa-psk', psk});
      if (state !== 'CONNECTED') throw Object.assign(new Error('join_failed'), {code: 'join_failed'});
      setPsk('');
      await onJoined(setBusy);
      setPicked(undefined);
    } catch (e) {
      setError(describeSetupError(e));
    } finally {
      setBusy('');
    }
  }

  const canJoin = !!picked && (picked.security === 'open' || psk.length >= 8);
  return (
    <Screen scroll header={<TopBar onBack={() => router.back()} title={active.name} trailing={<IconButton icon="refresh" label="Scan again" onPress={() => void scan()} />} />}>
      <View className="flex-row items-center gap-2.5 px-1" accessible accessibilityLabel={note}>
        <Icon name="check" size={18} strokeWidth={2.6} tone="success" />
        <Footnote>{note}</Footnote>
      </View>
      <View className="gap-2">
        <SectionHeading icon="wifi" label="Wi-Fi networks, strongest first" />
        <List.Section>
          {networks === null
            ? <List.Row title="Scanning…" accessory={<ActivityIndicator color={spinner} />} />
            : networks.length === 0
              ? <List.Row title="No networks found" />
              : networks.map(n => {
                const joinable = supported(n) && !openTwin(n, networks);
                const label = securityLabel(n, networks);
                return <List.Row key={`${n.ssid}|${n.security}`} title={n.ssid} detail={label}
                  accessibilityLabel={`${n.ssid}, ${label ?? 'secured with a password'}`}
                  accessory={<View className="flex-row items-center gap-2">
                    {n.security !== 'open' && <Icon name="lock" size={14} color={joinable ? 'text' : 'tertiary'} />}
                    <Icon name={bars(n.rssi)} size={16} color={joinable ? 'text' : 'tertiary'} />
                  </View>}
                  disabled={!joinable} onPress={() => { setError(''); setPsk(''); setPicked(n); }} />;
              })}
        </List.Section>
      </View>
      {scanError !== '' && <Notice tone="warning">{scanError}</Notice>}
      {lanHint && (
        <View className="flex-row items-center justify-center gap-2" accessible accessibilityLabel="With a LAN cable this step is skipped">
          <Icon name="cable" size={16} color="tertiary" /><Footnote tone="tertiary">With a LAN cable this step is skipped</Footnote>
        </View>
      )}

      <Sheet visible={!!picked} icon="wifi" title={picked?.ssid} subtitle={`${active.name} joins this network`}
        onClose={() => { if (!busy) setPicked(undefined); }}>
        {picked?.security === 'open' && (
          <Notice tone="warning">This network is open: it has no password and is not encrypted, and anyone nearby can create a network with this name. Prefer a network with a password.</Notice>
        )}
        {picked?.security === 'wpa-psk' && (
          <Field label={`Password for ${picked.ssid}`} icon="lock" secure autoFocus value={psk} onChangeText={setPsk}
            placeholder="At least 8 characters" returnKeyType="join" onSubmitEditing={() => canJoin && void join()} />
        )}
        {error !== '' && <Notice tone="warning">{error}</Notice>}
        {busy !== '' && <Footnote className="text-center">{busy}…</Footnote>}
        <PrimaryButton title="Join" busy={busy !== ''} disabled={!canJoin} onPress={() => void join()} />
      </Sheet>
    </Screen>
  );
}
