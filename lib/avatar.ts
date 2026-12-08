/** github.com/<handle>.png 403s when hotlinked, so use the avatar CDN. */
export const avatarUrl = (handle: string, size: number) => `https://avatars.githubusercontent.com/${encodeURIComponent(handle)}?s=${size}`;
