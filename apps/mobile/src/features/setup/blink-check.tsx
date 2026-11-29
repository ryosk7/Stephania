// The claim blink code (contracts/ble-protocol.md, "Device identity"):
// after the claim the device blinks its green activity LED 2-6 times, and
// the person says how many. Only the device in front of them can show the
// code of this phone's claim, so a look-alike over Bluetooth is caught
// before any Wi-Fi password is sent or LAN access is enrolled.
import {useState} from 'react';
import {View} from 'react-native';
import {ButtonRow, Footnote, Headline, Notice, SecondaryButton, TextButton} from '@/shared/ui';
import {describeSetupError} from './errors';
import {answerBlinks, blinkAgain, MAX_WRONG_COUNTS} from './flow';

const COUNTS = [2, 3, 4, 5, 6];

export function BlinkCheck({name, onConfirmed}: {name: string; onConfirmed(): void}) {
  const [wrong, setWrong] = useState(0);
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const stopped = wrong >= MAX_WRONG_COUNTS;

  async function answer(n: number) {
    if (await answerBlinks(n)) { onConfirmed(); return; }
    const tries = wrong + 1;
    setWrong(tries);
    setMessage(tries >= MAX_WRONG_COUNTS
      ? `The count still does not match. The device this phone is talking to may not be the ${name} in front of you. No Wi-Fi password was sent. Move away from other Bluetooth devices, write the microSD card again, and set it up again, or use a LAN cable.`
      : 'That is not the number this phone expects. Tap Blink again and count the blinks of the green light once more. If it keeps differing, another device nearby may be imitating yours.');
  }

  async function again() {
    setBusy(true);
    setMessage('');
    try {
      if (!(await blinkAgain())) setMessage(`${name} reports no activity light. Without it the device cannot be confirmed; set it up with a LAN cable and contact support.`);
    } catch (e) {
      setMessage(describeSetupError(e));
    } finally {
      setBusy(false);
    }
  }

  return (
    <View className="gap-3">
      <Headline className="text-center">{`How many times did the green light on your ${name} blink?`}</Headline>
      <Footnote className="text-center">The light is next to the power connector. It goes dark, blinks a few times, then goes back to normal.</Footnote>
      <ButtonRow>
        {COUNTS.map(n => (
          <SecondaryButton key={n} title={String(n)} disabled={stopped || busy} accessibilityLabel={`${n} blinks`} onPress={() => void answer(n)} />
        ))}
      </ButtonRow>
      {message !== '' && <Notice tone="warning">{message}</Notice>}
      {!stopped && <SecondaryButton title="Blink again" icon="refresh" busy={busy} accessibilityLabel={`Make ${name} blink its code again`} onPress={() => void again()} />}
      {!stopped && <TextButton title="It did not blink" onPress={() => setMessage(`Watch the green light on ${name} and tap Blink again. If it never blinks, the device you are connected to is not the one in front of you: do not continue, and set up with a LAN cable or away from other devices.`)} />}
    </View>
  );
}
