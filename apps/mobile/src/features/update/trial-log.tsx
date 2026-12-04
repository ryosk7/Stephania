// What the device recorded when a new version did not start or failed its
// checks (docs/UPDATE.md "When a trial fails"): the end of its log, and of
// the kernel log a panic left in RAM. Selectable, so it can be copied into
// a report.
import {View} from 'react-native';
import {Card, Footnote, Mono} from '@/shared/ui';

export function TrialLog({lines}: {lines: string[]}) {
  return (
    <Card>
      <Footnote tone="secondary">What the device recorded while trying the new version</Footnote>
      <View className="gap-0.5" accessibilityLabel={`Log, ${lines.length} lines`}>
        {lines.map((line, i) => <Mono key={i} selectable>{line}</Mono>)}
      </View>
    </Card>
  );
}
