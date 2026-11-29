// Manual rotation per camera (docs/PHONE.md "Rotation"). null is automatic:
// landscape, following how the phone is held. A fixed angle ignores the
// phone's movement; 90° and 270° send portrait frames. The choice belongs
// to this phone (how it is mounted), so it is stored here, not per device.
import AsyncStorage from '@react-native-async-storage/async-storage';
import type {CameraRole, Rotation} from '@modules/stephania-camera';

export type RotationSetting = Rotation | null;
export type Rotations = Record<CameraRole, RotationSetting>;

export const ROTATION_KEY = 'stephania.camera.rotation.v1';
export const AUTO: Rotations = {rear: null, front: null};

const ANGLES: readonly Rotation[] = [0, 90, 180, 270];
const isRotation = (v: unknown): v is Rotation => ANGLES.includes(v as Rotation);

/** Stored JSON → settings; anything unknown is automatic. */
export function parseRotations(raw: string | null): Rotations {
  let v: unknown;
  try { v = raw ? JSON.parse(raw) : null; } catch { return AUTO; }
  const o = (v && typeof v === 'object' ? v : {}) as Record<string, unknown>;
  return {rear: isRotation(o.rear) ? o.rear : null, front: isRotation(o.front) ? o.front : null};
}

/** Nearest quarter turn of an angle in degrees. */
export function quarter(angle: number): Rotation {
  return ANGLES[((Math.round(angle / 90) % 4) + 4) % 4]!;
}

/**
 * The angle after one tap on "Rotate": a quarter turn clockwise as the
 * person sees it in the preview, starting from what is shown now (the
 * automatic angle on the first tap). The front preview is mirrored, so its
 * frames turn the other way for the picture to turn clockwise on screen.
 */
export function nextRotation(role: CameraRole, setting: RotationSetting, appliedAngle: number): Rotation {
  const from = setting ?? quarter(appliedAngle);
  return quarter(from + (role === 'front' ? 270 : 90));
}

export async function loadRotations(): Promise<Rotations> {
  try { return parseRotations(await AsyncStorage.getItem(ROTATION_KEY)); } catch { return AUTO; }
}

export async function saveRotations(r: Rotations): Promise<void> {
  await AsyncStorage.setItem(ROTATION_KEY, JSON.stringify(r));
}
