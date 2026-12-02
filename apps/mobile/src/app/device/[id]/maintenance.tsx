import {useLocalSearchParams} from 'expo-router';
import {MaintenanceScreen} from '@/features/maintenance';
import {issueComputerAccess} from '@/features/setup';

export default function Route() {
  const {id} = useLocalSearchParams<{id: string}>();
  return <MaintenanceScreen deviceId={id} issueComputerAccess={issueComputerAccess} />;
}
