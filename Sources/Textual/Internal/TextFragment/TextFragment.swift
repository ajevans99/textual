import SwiftUI

// MARK: - Overview
//
// TextFragment renders attributed content as SwiftUI.Text with support for inline
// attachments, links, and selection. It uses a TextBuilder to construct and cache
// Text values, minimizing rebuilds during resize by keying on attachment sizes.
//
// Attachments are represented as placeholder images tagged with AttachmentAttribute. The
// actual attachment views are rendered in an overlay using the resolved Text.Layout
// geometry. Three modifiers are applied at the fragment level:
//
// - TextSelectionBackground renders selection highlights on macOS
// - AttachmentOverlay draws attachments at their run locations with selection-aware dimming
// - TextLinkInteraction handles tap gestures on links
//
// These overlays use backgroundPreferenceValue and overlayPreferenceValue to access
// Text.Layout and render in fragment-local coordinates. Fragment-level overlays enable
// coordinate space isolation and keep scrollable regions interactive.
//
// An ancestor view must define a named coordinate space (.textContainer) for the text
// container. TextFragment uses onGeometryChange to observe the container size and rebuild
// Text when attachment sizes need to change.
//
// TextFragment is used by InlineText and StructuredText (via BlockContent) to render
// attributed content with inline attachments, links, and selection.
//
// ## Reveal animation
//
// While `\.textStreamingEnabled` is true (see RevealAnimation.swift), newly-arrived content
// fades in via RevealTextRenderer instead of appearing immediately. `RevealState` tracks how
// far the reveal has progressed as a checkpoint (a glyph count, the date it was set, and the
// rate to advance from it); `currentGlyphCount(at:)` is a pure function of elapsed time, so a
// TimelineView only needs to mount while there's backlog left to drain — it unmounts the
// instant the reveal catches up, at which point ticking stops entirely.
//
// Selection is suppressed on an actively-revealing fragment by clearing its own contribution
// to the `Text.LayoutKey` preference (the same technique Overflow.swift uses to keep
// horizontally-scrolled regions out of an ancestor's selection collection) — an ancestor
// TextSelectionInteraction aggregates Text.LayoutKey from every descendant Text, so a fragment
// that clears its own entry is simply invisible to that collection while it's mid-fade, while
// every other, already-settled fragment remains selectable throughout.

struct TextFragment<Content: AttributedStringProtocol>: View {
  @Environment(\.textEnvironment) private var textEnvironment
  @Environment(\.textStreamingEnabled) private var textStreamingEnabled
  @Environment(\.textStreamingSessionActive) private var textStreamingSessionActive
  @Environment(\.revealAnimation) private var revealAnimation
  @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

  @State private var textBuilder: TextBuilder?
  @State private var revealState = RevealState()
  @State private var hasSeenInitialContent = false
  @State private var streamWasActive = false
  @State private var isFinishingReveal = false

  private let content: Content

  init(_ content: Content) {
    self.content = content
  }

  var body: some View {
    renderedText
      .onGeometryChange(for: CGSize?.self, of: \.textContainerSize) { size in
        guard let size, let textBuilder else { return }
        textBuilder.sizeChanged(size, environment: textEnvironment)
      }
      .onChange(of: content, initial: true) { oldValue, newValue in
        self.textBuilder = TextBuilder(newValue, environment: textEnvironment)
        updateRevealState(from: oldValue, to: newValue)
      }
      .onChange(of: textStreamingEnabled, initial: true) { oldValue, newValue in
        updateStreamingState(wasStreaming: oldValue, isStreaming: newValue)
      }
      .onChange(of: shouldAnimateReveal) { _, isEnabled in
        guard !isEnabled else { return }
        revealState.snapToFull()
        isFinishingReveal = false
      }
      .task(id: revealState.anchorDate) {
        guard isActivelyRevealing else { return }
        let remainingDuration = revealState.remainingDuration(at: Date())
        if remainingDuration > 0 {
          try? await Task.sleep(for: .seconds(remainingDuration))
          guard !Task.isCancelled else { return }
        }
        revealState.complete()
        if !textStreamingEnabled {
          isFinishingReveal = false
        }
      }
      .modifier(TextSelectionBackground())
      .modifier(AttachmentOverlay(attachments: content.attachments()))
      .modifier(TextLinkInteraction())
      // Clear this fragment's own Text.LayoutKey contribution while it's actively revealing, so
      // an ancestor TextSelectionInteraction's shared selection collection skips it. Applied
      // after the modifiers above, which still need the real, untransformed layout.
      .transformPreference(Text.LayoutKey.self) { value in
        if isActivelyRevealing {
          value = []
        }
      }
  }

  private var shouldAnimateReveal: Bool {
    revealAnimation.isEnabled && !accessibilityReduceMotion
  }

  private var shouldRenderReveal: Bool {
    shouldAnimateReveal && (textStreamingEnabled || streamWasActive || isFinishingReveal)
  }

  private var isActivelyRevealing: Bool {
    shouldRenderReveal && !revealState.isCaughtUp
  }

  @ViewBuilder
  private var renderedText: some View {
    if isActivelyRevealing {
      TimelineView(.animation) { timeline in
        text.textRenderer(
          RevealTextRenderer(
            revealedGlyphCount: revealState.currentGlyphCount(at: timeline.date),
            configuration: revealAnimation,
            settledGlyphCount: revealState.settledGlyphCount
          )
        )
      }
    } else {
      text
    }
  }

  private var text: Text {
    (textBuilder?.text ?? Text(verbatim: "")).customAttribute(TextFragmentAttribute())
  }

  private func updateRevealState(from oldValue: Content, to newValue: Content) {
    let now = Date()
    let change: RevealDiff.Change

    if hasSeenInitialContent {
      change = RevealDiff.classify(
        previousCharacters: oldValue.characters,
        newCharacters: newValue.characters,
        revealedCount: Int(revealState.currentGlyphCount(at: now))
      )
    } else {
      // SwiftUI's onChange(initial: true) hands us oldValue == newValue on the very first call —
      // treat the initial content as a fresh append from nothing so it reveals from scratch
      // rather than being misclassified as .unchanged (which would leave nothing on screen).
      change = .append(newCount: newValue.characters.count)
      hasSeenInitialContent = true
    }

    revealState.apply(change, configuration: revealAnimation, now: now)

    guard shouldAnimateReveal else {
      revealState.snapToFull()
      isFinishingReveal = false
      return
    }

    if !textStreamingEnabled {
      if textStreamingSessionActive {
        // This fragment is no longer the stream's active leaf. Settle it immediately; the
        // enclosing stream is still active and only its new last fragment should keep revealing.
        revealState.snapToFull()
        isFinishingReveal = false
      } else if shouldAnimateReveal && (streamWasActive || isFinishingReveal) {
        // Content and stream-state updates may arrive in either order in the same SwiftUI update.
        // Re-applying fast-finish here makes the final flushed content part of the same bounded,
        // deterministic catch-up regardless of callback ordering.
        revealState.fastFinish(configuration: revealAnimation, now: now)
        isFinishingReveal = !revealState.isCaughtUp
      } else {
        revealState.snapToFull()
        isFinishingReveal = false
      }
    }
  }

  private func updateStreamingState(wasStreaming: Bool, isStreaming: Bool) {
    streamWasActive = isStreaming

    guard wasStreaming, !isStreaming else { return }
    guard !textStreamingSessionActive else {
      revealState.snapToFull()
      isFinishingReveal = false
      return
    }
    guard shouldAnimateReveal else {
      revealState.snapToFull()
      isFinishingReveal = false
      return
    }

    revealState.fastFinish(configuration: revealAnimation, now: Date())
    isFinishingReveal = !revealState.isCaughtUp
  }
}

struct TextFragmentAttribute: TextAttribute {
}

extension Text.Layout {
  var isTextFragment: Bool {
    first?.first?[TextFragmentAttribute.self] != nil
  }
}

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
  static var textContainer: NamedCoordinateSpace {
    .named("textContainer")
  }
}

extension GeometryProxy {
  fileprivate var textContainerSize: CGSize? {
    bounds(of: .textContainer)?.size
  }
}
