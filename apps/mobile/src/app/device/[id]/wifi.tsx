import {useLocalSearchParams} from 'expo-router';
import {WifiSettingsScreen} from '@/features/setup';

export default function Route() {
  const {id} = useLocalSearchParams<{id: string}>();
  return <WifiSettingsScreen deviceId={id} />;
}
