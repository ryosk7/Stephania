// Maintenance code for one device (docs/MAINTENANCE.md). The laptop CLI
// (`stephctl ssh`) asks for this code to open a short maintenance window;
// the code is shown only after Face ID or the passcode. "Use from a Mac"
// gives that computer its own token (stephctl pair): the pairing string
// carries the CA pin, so nobody compares a fingerprint.
// The root code (`stephctl ssh --root`) is a separate code behind the same
// unlock and one more tap, so a normal code can never be used for root.
import * as Clipboard from 'expo-clipboard';
import * as Haptics from 'expo-haptics';
import * as LocalAuthentication from 'expo-local-authentication';
import {router} from 'expo-router';
import {useEffect, useState} from 'react';
import {View} from 'react-native';
import type {ManagementEnrollment} from '@stephania/provisioning-client';
import {DeviceGate, loadEnrollment, useDeviceClient, type DeviceClient, type Enrollment} from '@/shared/device';
import {Card, Footnote, Icon, List, ListIcon, Mono, Notice, Overline, PrimaryButton, Screen, SecondaryButton, SectionHeading, StatusView, Title, TopBar} from '@/shared/ui';
import {pairingString} from './pairing';
import {CodeCard} from './code-card';
import {useMaintenanceCode} from './use-maintenance-code';

const header = <TopBar onBack={() => router.back()} title="Maintenance" />;

/** Issues a token for another computer over Bluetooth (features/setup, wired by the route). */
export type IssueComputerAccess = (deviceId: string) => Promise<ManagementEnrollment>;

export function MaintenanceScreen({deviceId, issueComputerAccess}: {deviceId: string; issueComputerAccess: IssueComputerAccess}) {
  const handle = useDeviceClient(deviceId);
  const [e, setE] = useState<Enrollment | null>();
  useEffect(() => { loadEnrollment(deviceId).then(setE).catch(() => setE(null)); }, [deviceId]);
  return (
    <DeviceGate handle={handle}>
      {handle.state === 'ready' && e !== undefined && (e && e.maintenance !== 'none'
        ? <Maintenance client={handle.client} deviceId={deviceId} maintenance={e.maintenance} issueComputerAccess={issueComputerAccess} />
        : <Screen header={header}><StatusView icon="maintenance" tone="warning" title="No maintenance codes yet"
            body="This phone was set up before maintenance codes existed, or the device could not provide them. Set the device up again over Bluetooth to get them.">
            <PrimaryButton title="Set up" icon="bluetooth" accessibilityLabel="Set it up again next to the device" onPress={() => router.replace('/')} />
          </StatusView></Screen>)}
    </DeviceGate>
  );
}

function Maintenance({client, deviceId, maintenance, issueComputerAccess}: {client: DeviceClient; deviceId: string; maintenance: Exclude<Enrollment['maintenance'], 'none'>; issueComputerAccess: IssueComputerAccess}) {
  const {view, unlock} = useMaintenanceCode(client, deviceId, maintenance);
  const [copied, setCopied] = useState<'code' | 'root' | null>(null);
  const [showRoot, setShowRoot] = useState(false);
  useEffect(() => { if (!copied) return; const t = setTimeout(() => setCopied(null), 1500); return () => clearTimeout(t); }, [copied]);
  const shown = view.state === 'shown';
  // Locking (leaving the app) hides the root code again.
  useEffect(() => { if (!shown) setShowRoot(false); }, [shown]);
  const copy = (which: 'code' | 'root', value: string) =>
    void Clipboard.setStringAsync(value).then(() => { setCopied(which); void Haptics.selectionAsync(); });

  return (
    <Screen header={header} scroll footer={shown ? undefined
      : <PrimaryButton title="Show code" icon="lock" accessibilityLabel="Show the maintenance code after Face ID or the passcode"
          busy={view.state === 'unlocking'} onPress={() => void unlock()} />}>
      <Title>Maintenance access</Title>
      <Footnote>A computer on the same Wi-Fi asks for this code to open a short maintenance session on the device. Only give it to someone you trust to work on the device.</Footnote>
      {view.state === 'locked' && view.error ? <Notice tone="warning">{view.error}</Notice> : null}
      {shown && (
        <CodeCard code={view.code} secondsLeft={view.secondsLeft} source={view.source} copied={copied === 'code'}
          onCopy={() => copy('code', view.code)} />
      )}
      {shown && (showRoot
        ? <>
            <CodeCard root code={view.rootCode} secondsLeft={view.secondsLeft} source={view.source} copied={copied === 'root'}
              onCopy={() => copy('root', view.rootCode)} />
            <Footnote tone="warning">Only for a root session (stephctl ssh --root). Root can change everything on the device: give this code only for work that needs it.</Footnote>
          </>
        : <SecondaryButton title="Show root code" icon="lock" accessibilityLabel="Show the separate code for a root maintenance session"
            onPress={() => setShowRoot(true)} />)}
      <MacPairing deviceId={deviceId} issueComputerAccess={issueComputerAccess} />
      <List.Section heading={<SectionHeading icon="info" label="How it works" />} footer="A code works once. Getting codes on another phone stops this phone’s codes.">
        <List.Row title="The computer asks for a code" leading={<ListIcon icon="desktop" />} />
        <List.Row title="Show it here and type it there" leading={<ListIcon icon="maintenance" />} />
        <List.Row title="The session ends by itself within an hour" leading={<ListIcon icon="check" />} />
      </List.Section>
    </Screen>
  );
}

type Pairing = {state: 'idle' | 'busy' | 'copied'} | {state: 'error'; message: string};

/**
 * One tap: Face ID, then a token for the Mac over Bluetooth, copied as a
 * pairing string. On a Mac with the same Apple account the clipboard is
 * shared, so `stephctl pair` reads it and clears it.
 */
function MacPairing({deviceId, issueComputerAccess}: {deviceId: string; issueComputerAccess: IssueComputerAccess}) {
  const [p, setP] = useState<Pairing>({state: 'idle'});
  async function pair() {
    setP({state: 'busy'});
    try {
      const auth = await LocalAuthentication.authenticateAsync({promptMessage: 'Give a Mac access to this device', disableDeviceFallback: false});
      if (!auth.success) { setP({state: 'idle'}); return; }
      await Clipboard.setStringAsync(pairingString(await issueComputerAccess(deviceId)));
      void Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
      setP({state: 'copied'});
    } catch (e) {
      setP({state: 'error', message: e instanceof Error ? e.message : String(e)});
    }
  }
  return (
    <Card>
      <View className="flex-row items-center gap-2"><Icon name="desktop" size={16} color="secondary" /><Overline>Use from a Mac</Overline></View>
      {p.state === 'copied'
        ? <><Footnote>Copied. On the Mac, run:</Footnote><Mono selectable>stephctl pair</Mono></>
        : <Footnote>Gives the Mac its own access, without a password. Keep this phone next to the device.</Footnote>}
      {p.state === 'error' && <Notice tone="warning">{p.message}</Notice>}
      <SecondaryButton title={p.state === 'copied' ? 'Copy again' : 'Copy pairing for Mac'} icon="desktop" busy={p.state === 'busy'}
        accessibilityLabel="Give a Mac access to this device and copy the pairing" onPress={() => void pair()} />
    </Card>
  );
}
