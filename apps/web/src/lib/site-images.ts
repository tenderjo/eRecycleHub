import "server-only";
import { getLocale } from "next-intl/server";
import { loadPublicOptional, serverApi } from "@/lib/api/server";
import { fileUrl, pick } from "@/lib/format";

/** Photo slots on the public pages, replaceable in Admin > Page images (stored as settings keyed "image-<slot>"). */
export const SITE_IMAGES = {
  "home-why-1": "/images/content/fuel-gas-scrubber.jpg",
  "home-why-2": "/images/content/cable-spools.jpg",
  "home-why-3": "/images/content/desalter-vessel.jpg",
  "home-closing": "/images/content/separators.jpg",
  "about-banner": "/images/content/crude-coolers.jpg",
  "about-intro-1": "/images/content/amine-filter.jpg",
  "about-intro-2": "/images/content/sour-gas-filters.jpg",
  "about-gap": "/images/content/metering-skid.jpg",
  "about-solution": "/images/content/crude-analysers.jpg",
  "services-banner": "/images/content/boiler-package.jpg",
  "auctions-banner": "/images/content/pipe-stack.jpg",
} as const;

export type SiteImageSlot = keyof typeof SITE_IMAGES;

/** Resolver for this request: the uploaded photo (and its alt text) for a slot, or the bundled default. */
export async function siteImages() {
  const [client, locale] = await Promise.all([serverApi(), getLocale()]);
  const rows = (await loadPublicOptional(client.GET("/api/content/images")).catch(() => null)) ?? [];
  const byKey = new Map(rows.map((r) => [r.key, r]));
  return (slot: SiteImageSlot) => {
    const r = byKey.get(`image-${slot}`);
    return r?.imageFileId ? { src: fileUrl(r.imageFileId) ?? SITE_IMAGES[slot], alt: pick(locale, r.titleEn, r.titleAr) ?? "" } : { src: SITE_IMAGES[slot], alt: "" };
  };
}
