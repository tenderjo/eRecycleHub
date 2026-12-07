"use client";

import { ChevronLeft, ChevronRight } from "lucide-react";
import { useEffect, useState } from "react";

type Slide = { src: string; alt: string };

/**
 * Homepage hero photos: absolutely positioned behind the hero text, cross-fading every 6s, with arrows and dots.
 * Autoplay stops once the visitor uses the controls and never starts for prefers-reduced-motion.
 */
export function HeroSlider({ slides, labels }: { slides: Slide[]; labels: { prev: string; next: string; go: string } }) {
  const [index, setIndex] = useState(0);
  const [auto, setAuto] = useState(true);
  const n = slides.length;

  useEffect(() => {
    if (!auto || n < 2 || window.matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    const id = setInterval(() => setIndex((i) => (i + 1) % n), 6000);
    return () => clearInterval(id);
  }, [auto, n]);

  const go = (i: number) => {
    setAuto(false);
    setIndex((i + n) % n);
  };
  const arrow = "place-items-center rounded-full border border-white/30 bg-white/15 text-white backdrop-blur-md transition hover:bg-white/30";

  return (
    <>
      {slides.map((s, i) => (
        // eslint-disable-next-line @next/next/no-img-element
        <img
          key={s.src}
          src={s.src}
          alt={i === index ? s.alt : ""}
          aria-hidden={i !== index}
          fetchPriority={i === 0 ? "high" : "low"}
          loading={i === 0 ? undefined : "lazy"}
          className={`absolute inset-0 h-full w-full object-cover transition-opacity duration-1000 motion-reduce:transition-none ${i === index ? "opacity-100" : "opacity-0"}`}
        />
      ))}
      {n > 1 && (
        <>
          {/* Wide screens: arrows on the sides at mid-height, so they are on screen without scrolling. */}
          <button type="button" onClick={() => go(index - 1)} aria-label={labels.prev} className={`${arrow} absolute start-4 top-1/2 z-10 hidden h-12 w-12 -translate-y-1/2 xl:grid`}>
            <ChevronLeft className="h-6 w-6 rtl:rotate-180" aria-hidden />
          </button>
          <button type="button" onClick={() => go(index + 1)} aria-label={labels.next} className={`${arrow} absolute end-4 top-1/2 z-10 hidden h-12 w-12 -translate-y-1/2 xl:grid`}>
            <ChevronRight className="h-6 w-6 rtl:rotate-180" aria-hidden />
          </button>
        </>
      )}
      {n > 1 && (
        <div className="absolute inset-x-0 bottom-4 z-10 flex items-center justify-center gap-3 sm:bottom-6">
          <button type="button" onClick={() => go(index - 1)} aria-label={labels.prev} className={`${arrow} grid h-10 w-10 xl:hidden`}>
            <ChevronLeft className="h-5 w-5 rtl:rotate-180" aria-hidden />
          </button>
          <div className="flex items-center gap-2 rounded-full bg-black/20 px-3 py-2 backdrop-blur-md">
            {slides.map((s, i) => (
              <button
                key={s.src}
                type="button"
                onClick={() => go(i)}
                aria-label={labels.go.replace("{n}", String(i + 1))}
                aria-current={i === index}
                className={`h-2.5 rounded-full transition-all ${i === index ? "w-7 bg-orange" : "w-2.5 bg-white/70 hover:bg-white"}`}
              />
            ))}
          </div>
          <button type="button" onClick={() => go(index + 1)} aria-label={labels.next} className={`${arrow} grid h-10 w-10 xl:hidden`}>
            <ChevronRight className="h-5 w-5 rtl:rotate-180" aria-hidden />
          </button>
        </div>
      )}
    </>
  );
}
