import {useLocalSearchParams} from 'expo-router';
import {UpdateScreen} from '@/features/update';

export default function Route() {
  const {id} = useLocalSearchParams<{id: string}>();
  return <UpdateScreen deviceId={id} />;
}
