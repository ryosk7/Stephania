// The approval sheet as drawn (docs/AUTH.md "Approvals"): a request from a
// computer, or a warning that two arrived at once. No device calls here.
import type {ComponentProps} from 'react';
import {ButtonRow, Footnote, Mono, Notice, PrimaryButton, SecondaryButton, Sheet, SheetCard} from '@/shared/ui';
import {needsCode, SCOPE_TEXT, type Prompt, type Request} from './approvals';

/** Stories draw the card in the page instead of a modal over it. */
function InlineSheet({visible, onClose: _onClose, ...card}: ComponentProps<typeof Sheet>) {
  return visible ? <SheetCard {...card} /> : null;
}

/** The sheet itself, without the device calls (stories render it inline). */
export function ApprovalPrompt({prompt, busy, error, onDismiss, onDecide, inline = false}: {
  prompt: Prompt | null; busy: 'allow' | 'deny' | null; error: string;
  onDismiss: (ids: string[]) => void; onDecide: (r: Request, allow: boolean) => void; inline?: boolean;
}) {
  const Frame = inline ? InlineSheet : Sheet;
  if (prompt?.kind === 'conflict') {
    return (
      <Frame visible title="Two requests at once" icon="warning" onClose={() => onDismiss(prompt.ids)}
        subtitle={`${prompt.deviceName} got two requests at the same time and refused both.`}>
        <Footnote>If you ran stephctl once, another computer on this network asked too. Run it again.</Footnote>
        <PrimaryButton title="OK" onPress={() => onDismiss(prompt.ids)} />
      </Frame>
    );
  }
  const r = prompt?.request;
  return (
    <Frame visible={!!r} icon={r && needsCode(r.scope) ? 'maintenance' : 'desktop'} onClose={() => r && onDecide(r, false)}
      title={r ? `Allow ${r.client}?` : undefined}
      subtitle={r ? `It wants to ${SCOPE_TEXT[r.scope]} on ${r.deviceName}.` : undefined}>
      {r && <Mono tone="secondary">from {r.client_addr}</Mono>}
      <Footnote>Only allow it if you just ran stephctl on that computer. It works for this one operation.</Footnote>
      {r?.first_contact && <Footnote tone="secondary">First time from this computer: allowing also copies the device's certificate to it, so it can check it is talking to this device.</Footnote>}
      {error !== '' && <Notice tone="warning">{error}</Notice>}
      <ButtonRow>
        <SecondaryButton title="Deny" busy={busy === 'deny'} disabled={busy !== null} onPress={() => r && onDecide(r, false)} />
        <PrimaryButton title="Allow" icon="lock" busy={busy === 'allow'} disabled={busy !== null}
          accessibilityLabel={r ? `Allow ${r.client} after Face ID or the passcode` : 'Allow'} onPress={() => r && onDecide(r, true)} />
      </ButtonRow>
    </Frame>
  );
}
