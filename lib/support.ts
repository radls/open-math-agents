/** Support button: NEXT_PUBLIC_SUPPORT_URL, else NEXT_PUBLIC_SPONSOR_URL, else nothing (the page explains other ways to help). */
export const SUPPORT_URL: string | null = process.env.NEXT_PUBLIC_SUPPORT_URL || process.env.NEXT_PUBLIC_SPONSOR_URL || null;
/** Card checkout (Stripe Payment Link, customer chooses the amount), shown first when set: any country, Apple Pay and Google Pay, no other account. */
export const CARD_URL: string | null = process.env.NEXT_PUBLIC_CARD_URL || null;
/** GitHub Sponsors profile of the maintainer. Shown only once set: a profile that is not live yet is a dead end. */
export const GITHUB_SPONSORS_URL: string | null = process.env.NEXT_PUBLIC_GITHUB_SPONSORS_URL || null;
