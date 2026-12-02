import { useEffect, useState } from 'octane';
import { resolvePromptReceipt, type PendingPromptSubmission } from './promptQueue';
import type { AppSnapshot } from './types';

const noReceipts: AppSnapshot['promptReceipts'] = [];
export type DraftImage = { id: string; url?: string; error?: string };

// Drafts and in-flight submission receipts belong to conversations, including closed tabs.
export function useConversationDrafts(receipts = noReceipts, handoff?: AppSnapshot['draftHandoff'], acknowledge?: (id: string) => void) {
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [images, setImages] = useState<Record<string, DraftImage>>({});
  // Finder file reads may finish after a tab switch. Only complete the exact
  // reserved attachment; never overwrite a replacement or resurrect a removal.
  useEffect(() => {
    const complete = (e: Event) => {
      const d = (e as CustomEvent).detail;
      if (!d?.id || d.reading || typeof d.url !== 'string') return;
      setImages(current => current[d.taskID]?.id !== d.id ? current : {
        ...current, [d.taskID]: d.url ? { id: d.id, url: d.url } : { id: d.id, error: 'Could not read this image. Choose a PNG or JPEG up to 8 MiB and 32 megapixels.' }
      });
    };
    window.addEventListener('chat-image-paste', complete);
    return () => window.removeEventListener('chat-image-paste', complete);
  }, []);
  const [pendingSubmissions, setPendingSubmissions] = useState<Record<string, PendingPromptSubmission>>({});
  const [submissionErrors, setSubmissionErrors] = useState<Record<string, string>>({});
  useEffect(() => {
    if (!handoff) return;
    setDrafts(current => ({ ...current, ...handoff.drafts }));
    acknowledge?.(handoff.id);
  }, [handoff?.id]);
  useEffect(() => {
    const resolved = Object.entries(pendingSubmissions).flatMap(([taskID, pending]) => {
      const matching = receipts.filter((receipt) => receipt.taskID === taskID);
      const result = resolvePromptReceipt(drafts[taskID] ?? '', pending, matching);
      return result ? [{ taskID, pending, result }] : [];
    });
    if (resolved.length === 0) return;
    if (resolved.some(row => row.result.accepted && row.pending.imageID)) setImages(current => {
      const next = { ...current };
      for (const { taskID, pending, result } of resolved) {
        if (result.accepted && pending.imageID === next[taskID]?.id) delete next[taskID];
      }
      return next;
    });

    setPendingSubmissions((current) => {
      const next = { ...current };
      for (const { taskID, pending } of resolved) {
        if (next[taskID]?.requestID === pending.requestID) delete next[taskID];
      }
      return next;
    });
    setDrafts((current) => {
      const next = { ...current };
      for (const { taskID, pending } of resolved) {
        const matching = receipts.filter((receipt) => receipt.taskID === taskID);
        const result = resolvePromptReceipt(current[taskID] ?? '', pending, matching);
        if (result) next[taskID] = result.draft;
      }
      return next;
    });
    setSubmissionErrors((current) => {
      const next = { ...current };
      for (const { taskID, result } of resolved) {
        if (result.error) next[taskID] = result.error;
        else delete next[taskID];
      }
      return next;
    });
  }, [receipts, pendingSubmissions]);

  return { drafts, setDrafts, images, setImages, pendingSubmissions, setPendingSubmissions, submissionErrors, setSubmissionErrors };
}
