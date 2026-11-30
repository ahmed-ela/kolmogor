import { describe, expect, test } from 'bun:test';
import { activityDisclosureOpen } from '../src/activityTimeline';

describe('activity disclosure state', () => {
  test('defaults to collapsed while working before a final answer starts', () => {
    expect(activityDisclosureOpen(true, false)).toBe(false);
  });

  test('stays collapsed across reasoning, commentary, tools, and empty placeholders unless opened manually', () => {
    const snapshots = [
      { phase: 'reasoning', hasFinalAnswer: false },
      { phase: 'commentary-started', hasFinalAnswer: false },
      { phase: 'commentary-completed', hasFinalAnswer: false },
      { phase: 'tool-started', hasFinalAnswer: false },
      { phase: 'tool-completed', hasFinalAnswer: false },
      { phase: 'empty-final-placeholder', hasFinalAnswer: false },
    ];
    for (const snapshot of snapshots) {
      expect(activityDisclosureOpen(true, snapshot.hasFinalAnswer)).toBe(false);
    }
  });

  test('remains collapsed when a final answer starts and after completion', () => {
    expect(activityDisclosureOpen(true, false)).toBe(false);
    expect(activityDisclosureOpen(true, true)).toBe(false);
    expect(activityDisclosureOpen(false, true)).toBe(false);
  });

  test('inactive activity is collapsed when the user has not set an override', () => {
    expect(activityDisclosureOpen(false, false)).toBe(false);
    expect(activityDisclosureOpen(false, true)).toBe(false);
  });

  test('manual open and manual closed both take precedence in every phase', () => {
    for (const isRunning of [false, true]) {
      for (const hasFinalAnswer of [false, true]) {
        expect(activityDisclosureOpen(isRunning, hasFinalAnswer, true)).toBe(true);
        expect(activityDisclosureOpen(isRunning, hasFinalAnswer, false)).toBe(false);
      }
    }
  });

  test('a manually closed disclosure never reopens due to continued updates or resumed work', () => {
    const manualOpen = false;
    const phases = [
      { isRunning: true, hasFinalAnswer: false },
      { isRunning: true, hasFinalAnswer: false },
      { isRunning: false, hasFinalAnswer: false },
      { isRunning: true, hasFinalAnswer: false },
      { isRunning: true, hasFinalAnswer: true },
      { isRunning: false, hasFinalAnswer: true },
    ];
    expect(phases.map(({ isRunning, hasFinalAnswer }) =>
      activityDisclosureOpen(isRunning, hasFinalAnswer, manualOpen),
    )).toEqual([false, false, false, false, false, false]);
  });

  test('a manually opened disclosure survives final streaming and turn completion', () => {
    const manualOpen = true;
    expect(activityDisclosureOpen(true, false, manualOpen)).toBe(true);
    expect(activityDisclosureOpen(true, true, manualOpen)).toBe(true);
    expect(activityDisclosureOpen(false, true, manualOpen)).toBe(true);
  });

  test('undefined defaults to collapsed while manual true opens it', () => {
    expect(activityDisclosureOpen(true, false, undefined)).toBe(false);
    expect(activityDisclosureOpen(true, false, true)).toBe(true);
  });

  test('independently keyed groups do not share manual preferences', () => {
    const preferences: Record<string, boolean | undefined> = {
      'task-one:turn-one': false,
      'task-one:turn-two': true,
    };
    expect(activityDisclosureOpen(true, false, preferences['task-one:turn-one'])).toBe(false);
    expect(activityDisclosureOpen(false, true, preferences['task-one:turn-two'])).toBe(true);
    expect(activityDisclosureOpen(true, false, preferences['task-two:turn-one'])).toBe(false);
  });
});
