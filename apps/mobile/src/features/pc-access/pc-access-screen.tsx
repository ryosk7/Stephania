// Opening the Studio on a PC. The PC trusts the device's PC CA, which can
// only vouch for <host>.local (docs/AUTH.md). The trusted way to get it
// there is the file itself, shared from this phone: the phone fetched it
// over the pinned connection and checked it against the fingerprint the
// device delivered sealed over Bluetooth. Downloading it on the PC is the
// fallback; that download is not authenticated (anyone on the LAN can
// answer for the device's name), so it must be compared with the
// fingerprint shown here before it is installed.
import {router} from 'expo-router';
import {File, Paths} from 'expo-file-system';
import * as Sharing from 'expo-sharing';
import {useEffect, useState} from 'react';
import {Share, View} from 'react-native';
import PinnedFetch from '@modules/stephania-pinned-fetch';
import type {ManagementEnrollment} from '@stephania/provisioning-client';
import {DeviceClient, formatFingerprint, loadEnrollment} from '@/shared/device';
import {Card, Icon, List, ListIcon, Mono, Notice, Overline, PrimaryButton, Screen, SecondaryButton, SectionHeading, StatusView, Title, TopBar} from '@/shared/ui';

type Cert = {der: Uint8Array; sha256: string};

export function PcAccessScreen({deviceId}: {deviceId: string}) {
  const [e, setE] = useState<ManagementEnrollment | null>();
  const [cert, setCert] = useState<Cert | 'error'>();
  const [shareError, setShareError] = useState('');
  useEffect(() => {
    let alive = true;
    loadEnrollment(deviceId).then(en => {
      if (!alive) return;
      setE(en);
      if (en) new DeviceClient(en, PinnedFetch).pcCertificate().then(c => alive && setCert(c), () => alive && setCert('error'));
    }).catch(() => alive && setE(null));
    return () => { alive = false; };
  }, [deviceId]);
  const header = <TopBar onBack={() => router.back()} title="Open on PC" />;
  if (e === undefined) return <Screen header={header}><StatusView icon={'desktop'} title="Loading…" /></Screen>;
  if (e === null) return <Screen header={header}><StatusView icon={'warning'} tone="warning" title="No access" body="This phone has no access to this Stephania device. Set it up again from Wi-Fi setup." /></Screen>;
  const url = e.urls[0]!;
  // Before the certificate arrives, the fingerprint delivered over Bluetooth.
  const sha = cert && cert !== 'error' ? cert.sha256 : e.pcCaSha256;
  const fingerprint = sha ? formatFingerprint(sha) : '';
  const download = `${url}ca.crt`;

  async function shareFile() {
    if (!cert || cert === 'error') return;
    setShareError('');
    try {
      const file = new File(Paths.cache, 'stephania-ca.crt');
      file.create({overwrite: true});
      file.writeSync(cert.der);
      await Sharing.shareAsync(file.uri, {mimeType: 'application/x-x509-ca-cert', UTI: 'public.x509-certificate', dialogTitle: 'Send the certificate to your PC'});
    } catch (err) {
      setShareError(`Could not share the file (${String((err as Error)?.message ?? err)}). Use the download below instead.`);
    }
  }

  return (
    <Screen header={header} scroll footer={
      <PrimaryButton title="Send certificate" icon={'share'} busy={cert === undefined} disabled={cert === 'error'}
        accessibilityLabel="Send the certificate file to your PC" onPress={() => void shareFile()} />}>
      <Title>Open the Studio on a PC</Title>
      <Card>
        <View className="flex-row items-center gap-2"><Icon name="desktop" size={16} color="secondary" /><Overline>Address</Overline></View>
        <Mono selectable>{url}</Mono>
        {fingerprint !== '' && <>
          <View className="mt-1 flex-row items-center gap-2"><Icon name="lock" size={16} color="secondary" /><Overline>Certificate SHA-256</Overline></View>
          <Mono selectable>{fingerprint}</Mono>
        </>}
      </Card>
      {cert === 'error' && <Notice tone="warning">This phone could not fetch the certificate from the device. Make sure the phone is on the same network as the device and try again, or use the download below.</Notice>}
      {shareError !== '' && <Notice tone="warning">{shareError}</Notice>}
      <List.Section heading={<SectionHeading icon="info" label="Steps" />} footer="The certificate can only vouch for this device's name: it cannot be used for other websites or addresses.">
        <List.Row title="Send the certificate to the PC" detail="Tap Send certificate: AirDrop, e-mail it to yourself, or save it to a shared folder. This phone checked it with the device over a secure connection." leading={<ListIcon icon="share" />} />
        <List.Row title="Install it as a trusted root on the PC" detail="Windows: open stephania-ca.crt, Install Certificate, Local Machine, Trusted Root Certification Authorities · macOS: open it in Keychain Access, then set Always Trust · Linux and Firefox: import it as an authority for websites." leading={<ListIcon icon="lock" />} />
        <List.Row title="Join the same network and open the address" detail="Use the address above (the device name, not a number) and sign in." leading={<ListIcon icon="arrow" />} />
      </List.Section>
      <List.Section heading={<SectionHeading icon="warning" label="No way to send a file?" />}
        footer="Anyone on the same network can pretend to be this device and offer another file. Install a downloaded certificate only if all 64 characters of its SHA-256 match the fingerprint above; otherwise delete it.">
        <List.Row title={`Download ${download} on the PC`} detail="The browser warns that the connection is not private. That is expected for this download only; do not sign in on that page." leading={<ListIcon icon="desktop" />} />
        <List.Row title="Compute the file's SHA-256 and compare it" detail="Windows: certutil -hashfile stephania-ca.crt SHA256 · macOS: shasum -a 256 stephania-ca.crt · Linux: sha256sum stephania-ca.crt. Letter case and spaces do not matter." leading={<ListIcon icon="check" />} />
      </List.Section>
      <SecondaryButton title="Share address" icon={'share'} accessibilityLabel="Share the address and fingerprint as text"
        onPress={() => void Share.share({message: `${url}\nCertificate fingerprint (SHA-256): ${fingerprint}`})} />
    </Screen>
  );
}
