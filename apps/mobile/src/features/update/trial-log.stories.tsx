import type {Meta, StoryObj} from '@storybook/react-native';
import {TrialLog} from './trial-log';

const meta = {title: 'Update/Trial log', component: TrialLog, args: {lines: [
  '--- kernel log before the reset (pstore)',
  '[    2.104512] VFS: Cannot open root device "PARTLABEL=rootfs-b" or unknown-block(0,0): error -6',
  '[    2.104530] Kernel panic - not syncing: VFS: Unable to mount root fs on unknown-block(0,0)',
]}} satisfies Meta<typeof TrialLog>;
export default meta;

export const KernelPanic: StoryObj<typeof meta> = {};
export const ServiceLog: StoryObj<typeof meta> = {args: {lines: [
  '--- log of the trial boot',
  '[   14.220001] systemd[1]: stephania.service: Main process exited, code=exited, status=1/FAILURE',
  '[   14.220093] systemd[1]: stephania.service: Failed with result \'exit-code\'.',
]}};
