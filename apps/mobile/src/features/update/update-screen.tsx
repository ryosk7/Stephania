// Software update for one device (docs/UPDATE.md "Updating from the
// network"), opened from the device screen. It always shows the installed
// version and what the device is doing; opening it looks for a newer
// release. The device downloads and installs by itself.
import {router} from 'expo-router';
import {View} from 'react-native';
import {DeviceGate, useDeviceClient, type DeviceClient} from '@/shared/device';
import {Card, Footnote, Headline, List, ListIcon, Notice, PrimaryButton, Screen, SecondaryButton, StatusView, Title, TopBar} from '@/shared/ui';
import {TrialLog} from './trial-log';
import {updateView, type UpdateView} from './update';
import {useUpdate} from './use-update';

const header = <TopBar onBack={() => router.back()} title="Software update" />;

export function UpdateScreen({deviceId}: {deviceId: string}) {
  const handle = useDeviceClient(deviceId);
  return (
    <DeviceGate handle={handle}>
      {handle.state === 'ready' && <Update client={handle.client} />}
    </DeviceGate>
  );
}

function Update({client}: {client: DeviceClient}) {
  const {update, error, busy, check, install} = useUpdate(client);
  if (!update) {
    return (
      <Screen header={header}>
        {error !== ''
          ? <StatusView icon="warning" tone="warning" title="Could not reach the device" body={error} />
          : <StatusView icon="update" title="Checking for updates" body="Asking the device for its software version." />}
      </Screen>
    );
  }
  const view = updateView(update);
  const act = view.action;
  return (
    <Screen header={header} scroll footer={act && (act.kind === 'install'
      ? <PrimaryButton title={act.title} icon="update" busy={busy} onPress={() => void install()} />
      : <SecondaryButton title={act.title} icon="update" busy={busy} onPress={() => void check()} />)}>
      <Title>Device software</Title>
      <List.Section>
        <List.Row title="Installed version" leading={<ListIcon icon="info" />} value={<Headline>{view.installed}</Headline>} />
      </List.Section>
      <StateCard view={view} />
      {view.log && view.log.length > 0 && <TrialLog lines={view.log} />}
      {error !== '' && <Notice tone="warning">{error}</Notice>}
      <Footnote>Streaming must be stopped while the device installs. If the new version does not start, the device goes back to the version it had.</Footnote>
    </Screen>
  );
}

function StateCard({view}: {view: UpdateView}) {
  return (
    <Card>
      <View className="flex-row items-center gap-3" accessible accessibilityLabel={`${view.title}. ${view.detail}`}>
        <ListIcon icon="update" />
        <View className="flex-1 gap-0.5">
          <Headline>{view.title}</Headline>
          <Footnote tone="secondary">{view.detail}</Footnote>
        </View>
      </View>
      {typeof view.progress === 'number' && (
        <View className="h-1.5 overflow-hidden rounded-full bg-fill" accessibilityRole="progressbar"
          accessibilityValue={{min: 0, max: 100, now: Math.round(view.progress * 100)}}>
          <View className="h-full rounded-full bg-text" style={{width: `${Math.round(view.progress * 100)}%`}} />
        </View>
      )}
    </Card>
  );
}
