export function validPropertyCoordinates(value) {
  if (value == null) return true;
  if (typeof value !== 'object' || Array.isArray(value) || Object.keys(value).length !== 2) return false;
  const {latitude, longitude} = value;
  return Number.isFinite(latitude) && Math.abs(latitude) <= 90 &&
    Number.isFinite(longitude) && Math.abs(longitude) <= 180;
}
