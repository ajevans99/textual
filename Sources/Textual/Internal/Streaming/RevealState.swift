import Foundation

// MARK: - Overview
//
// RevealState is the per-TextFragment state machine that ties RevealDiff (classifying how
// content changed) and RevealClock (the pure rate/position math) together. It holds a checkpoint
// — a glyph count, the date it was set, and the rate to advance from it — plus the current
// target glyph count. `currentGlyphCount(at:)` is a pure function of that checkpoint and how much
// time has elapsed, so no per-frame mutation is needed: TextFragment's TimelineView just calls it
// with the current date each tick.
//
// The active wave runs to `target + fadeWindow` so trailing glyphs can reach full opacity.
// `settledGlyphCount` separately records the real content frontier that is already fully visible.
// When another chunk arrives after catch-up, the wave restarts at that real frontier rather than
// carrying the padded clock value forward and accidentally pre-revealing the new chunk.

struct RevealState: Equatable {
  private(set) var anchorGlyphCount: Double = 0
  private(set) var anchorDate: Date = .distantPast
  private(set) var rate: Double = 0
  private(set) var targetGlyphCount: Int = 0
  private(set) var revealCeiling: Double = 0
  private(set) var settledGlyphCount: Int = 0

  /// The revealed glyph count at `date`, given the current checkpoint.
  func currentGlyphCount(at date: Date) -> Double {
    RevealClock.revealedGlyphCount(
      anchorGlyphCount: anchorGlyphCount,
      target: revealCeiling,
      rate: rate,
      elapsed: date.timeIntervalSince(anchorDate)
    )
  }

  /// Whether the checkpoint has already fully drained toward the ceiling — i.e. no ticking is
  /// needed right now.
  var isCaughtUp: Bool {
    anchorGlyphCount >= revealCeiling
  }

  /// The wall-clock time remaining until the current checkpoint reaches its ceiling.
  func remainingDuration(at date: Date) -> TimeInterval {
    let remaining = max(0, revealCeiling - currentGlyphCount(at: date))
    guard remaining > 0, rate.isFinite, rate > 0 else { return 0 }
    return remaining / rate
  }

  /// Updates state in response to a content change, given how the content changed relative to
  /// what was previously shown.
  mutating func apply(
    _ change: RevealDiff.Change,
    configuration: RevealAnimation,
    now: Date
  ) {
    switch change {
    case .unchanged:
      return

    case .append(let newCount), .reflowAheadOfFrontier(let newCount):
      recheckpoint(target: newCount, isStreamEnding: false, configuration: configuration, now: now)

    case .reflowBehindFrontier(let safeCount, let newCount):
      // Never animate a re-hide: jump forward (never back) to at least `safeCount` instantly,
      // then resume normal reveal toward `newCount`.
      let current = currentGlyphCount(at: now)
      anchorGlyphCount = max(current, Double(safeCount))
      anchorDate = now
      recheckpoint(target: newCount, isStreamEnding: false, configuration: configuration, now: now)
    }
  }

  /// Re-anchors toward the same target using the aggressive stream-end catch-up rate, so any
  /// remaining backlog resolves almost immediately rather than continuing at the nominal pace.
  /// Call when streaming ends — never when reveal is merely being turned off (see `snapToFull`).
  mutating func fastFinish(configuration: RevealAnimation, now: Date) {
    guard configuration.streamEndCatchUpDuration > 0 else {
      complete()
      return
    }
    recheckpoint(
      target: targetGlyphCount, isStreamEnding: true, configuration: configuration, now: now
    )
  }

  /// Snaps immediately to full length with no animated catch-up at all. Use when reveal stops
  /// for a reason unrelated to the stream ending (Reduce Motion, `isEnabled == false`, or this
  /// fragment no longer being the active one) — see `fastFinish` for the stream-ending case.
  mutating func snapToFull() {
    complete()
  }

  /// Marks the current reveal checkpoint as fully settled.
  mutating func complete() {
    settledGlyphCount = targetGlyphCount
    anchorGlyphCount = Double(targetGlyphCount)
    anchorDate = .distantPast
    rate = 0
    revealCeiling = Double(targetGlyphCount)
  }

  private mutating func recheckpoint(
    target: Int, isStreamEnding: Bool, configuration: RevealAnimation, now: Date
  ) {
    let interpolatedCurrent = currentGlyphCount(at: now)
    let fadeWindow = max(0, configuration.fadeWindow)
    let previousTarget = targetGlyphCount
    let previousWaveCaughtUp = interpolatedCurrent >= revealCeiling
    let current: Double

    if previousWaveCaughtUp {
      settledGlyphCount = max(settledGlyphCount, previousTarget)
      current = Double(previousTarget)
    } else {
      let newlySettled = Int(max(0, interpolatedCurrent - fadeWindow).rounded(.down))
      settledGlyphCount = max(settledGlyphCount, min(target, newlySettled))
      current = interpolatedCurrent
    }

    if settledGlyphCount >= target {
      targetGlyphCount = target
      complete()
      return
    }

    let newCeiling = Double(target) + fadeWindow
    let backlog = max(0, newCeiling - current)

    rate = RevealClock.effectiveRate(
      backlogGlyphs: backlog, isStreamEnding: isStreamEnding, configuration: configuration
    )
    anchorGlyphCount = current
    anchorDate = now
    targetGlyphCount = target
    revealCeiling = newCeiling
  }
}
