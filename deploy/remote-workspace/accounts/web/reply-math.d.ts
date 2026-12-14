export type ReplyMath = { raw: string; tex: string; display: boolean };
export function woff2Styles(css: string): string;
export function matchMath(src: string, pos?: number, end?: number): ReplyMath | undefined;
export function matchDisplay(src: string, pos?: number, end?: number): ReplyMath | undefined;
export function typesetMath(math: ReplyMath, katex: { renderToString(tex: string, options: object): string }): string | null;
