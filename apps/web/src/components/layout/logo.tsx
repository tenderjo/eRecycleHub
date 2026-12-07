import { cn } from "@/lib/format";

/** The eRecycleHUB logo (transparent PNG; on dark backgrounds, `inverted`, it sits on a white chip so the teal wordmark stays readable). */
export function Logo({ className, inverted }: { className?: string; inverted?: boolean }) {
  return (
    // eslint-disable-next-line @next/next/no-img-element -- static brand asset served from /public
    <img
      src="/erecyclehub-logo.png"
      alt="eRecycleHUB"
      className={cn("h-14 w-auto max-w-[190px] object-contain sm:h-16", inverted && "h-24 rounded-2xl bg-white p-2 sm:h-24", className)}
    />
  );
}
