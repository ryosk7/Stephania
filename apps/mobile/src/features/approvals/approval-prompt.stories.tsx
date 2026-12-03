import type {Meta, StoryObj} from '@storybook/react-native';
import type {Request} from './approvals';
import {ApprovalPrompt} from './approval-prompt';

const request = (more: Partial<Request> = {}): Request => ({
  id: '1a2b3c4d', client: 'MacBook-Pro', client_addr: '192.168.0.12', scope: 'update', state: 'pending', first_contact: false,
  created_at_unix: 0, expires_at_unix: 120, deviceId: 'd', deviceName: 'Stephania', ...more,
});

const meta = {
  title: 'Approvals/Request', component: ApprovalPrompt,
  args: {prompt: {kind: 'approve', request: request()}, busy: null, error: '', inline: true, onDismiss: () => undefined, onDecide: () => undefined},
} satisfies Meta<typeof ApprovalPrompt>;
export default meta;

type Story = StoryObj<typeof meta>;
export const Update: Story = {};
export const RootSession: Story = {args: {prompt: {kind: 'approve', request: request({scope: 'maintenance_root'})}}};
export const FirstContact: Story = {args: {prompt: {kind: 'approve', request: request({first_contact: true, scope: 'status'})}}};
export const Failed: Story = {args: {error: 'Cannot reach the Stephania device'}};
export const Conflict: Story = {args: {prompt: {kind: 'conflict', deviceId: 'd', deviceName: 'Stephania', ids: ['a', 'b']}}};
