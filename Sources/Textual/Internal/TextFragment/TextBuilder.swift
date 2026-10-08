import SwiftUI

// MARK: - Overview
//
// TextBuilder constructs SwiftUI.Text from attributed content with inline attachments.
// It caches Text values keyed by attachment sizes to avoid unnecessary rebuilds during
// resize. When the container size changes, attachment sizes are recomputed and the cache
// is consulted. If the new sizes hash to the same key, the cached Text is reused.
//
// The cache key is derived from the hash of [AttachmentKey: CGSize]. Since attachment
// sizes often remain constant or repeat during incremental resize (e.g., window resizing),
// this compact key enables effective caching without storing the full proposal or
// attributed string. The cache has a count limit of 10 to prevent unbounded growth.
//
// Runs with attachments are converted to placeholder images sized by the attachment's
// sizeThatFits(_:in:) result. Placeholders are tagged with AttachmentAttribute so overlays
// can identify and render the actual attachment views at the resolved layout positions.

extension TextFragment {
  @MainActor @Observable final class TextBuilder {
    var text: Text

    @ObservationIgnored private let content: Content
    @ObservationIgnored private let cache: NSCache<KeyBox<[AttachmentKey: CGSize]>, Box<Text>>

    init(_ content: Content, environment: TextEnvironmentValues) {
      let attachmentSizes = content.attachmentSizes(for: .unspecified, in: environment)

      self.text = Text(
        attributedString: content,
        attachmentSizes: attachmentSizes,
        in: environment
      )
      self.content = content
      self.cache = NSCache()
      self.cache.countLimit = 10

      self.cache.setObject(Box(self.text), forKey: KeyBox(attachmentSizes))
    }

    func sizeChanged(_ size: CGSize, environment: TextEnvironmentValues) {
      let attachmentSizes = content.attachmentSizes(for: .init(size), in: environment)
      let cacheKey = KeyBox(attachmentSizes)

      if let text = cache.object(forKey: cacheKey) {
        self.text = text.wrappedValue
      } else {
        let text = Text(
          attributedString: content,
          attachmentSizes: attachmentSizes,
          in: environment
        )
        cache.setObject(Box(text), forKey: cacheKey)

        self.text = text
      }
    }
  }
}

extension Text {
  fileprivate init(
    attributedString: some AttributedStringProtocol,
    attachmentSizes: [AttachmentKey: CGSize],
    in environment: TextEnvironmentValues
  ) {
    var textValues: [Text] = []
    // Adjacent plain runs sharing a link are merged into one Text so long, richly formatted
    // content doesn't produce one concatenation per attribute run.
    var pendingRange: Range<AttributedString.Index>?
    var pendingLink: URL?

    func flushPending() {
      guard let range = pendingRange else { return }
      var text = Text(AttributedString(attributedString[range]))
      // Add link attribute for TextLinkInteraction
      if let pendingLink {
        text = text.customAttribute(LinkAttribute(pendingLink))
      }
      textValues.append(text)
      pendingRange = nil
      pendingLink = nil
    }

    for run in attributedString.runs {
      var runEnvironment = environment
      runEnvironment.font = run.font ?? environment.font

      let key = run.textual.attachment.map {
        AttachmentKey(attachment: $0, font: runEnvironment.font)
      }

      if let key, let size = attachmentSizes[key] {
        flushPending()

        // Create placeholder
        var text = Text(placeholderSize: size)
          .baselineOffset(key.attachment.baselineOffset(in: runEnvironment))
          .customAttribute(
            AttachmentAttribute(
              key.attachment,
              presentationIntent: run.presentationIntent
            )
          )
        // Add link attribute for TextLinkInteraction
        if let link = run.link {
          text = text.customAttribute(LinkAttribute(link))
        }
        textValues.append(text)
      } else if let range = pendingRange, pendingLink == run.link {
        pendingRange = range.lowerBound..<run.range.upperBound
      } else {
        flushPending()
        pendingRange = run.range
        pendingLink = run.link
      }
    }
    flushPending()

    self = Text(concatenating: textValues[...])
  }

  /// Concatenates as a balanced tree; SwiftUI resolves `Text + Text` recursively, so a linear
  /// chain over many fragments overflows the main thread's stack.
  private init(concatenating texts: ArraySlice<Text>) {
    switch texts.count {
    case 0:
      self.init(verbatim: "")
    case 1:
      self = texts[texts.startIndex]
    default:
      let middle = texts.startIndex + texts.count / 2
      self = Text(concatenating: texts[..<middle]) + Text(concatenating: texts[middle...])
    }
  }

  private init(placeholderSize size: CGSize) {
    self.init(SwiftUI.Image(size: size) { _ in })
  }
}

extension AttributedStringProtocol {
  fileprivate func attachmentSizes(
    for proposal: ProposedViewSize, in environment: TextEnvironmentValues
  ) -> [AttachmentKey: CGSize] {
    Dictionary(
      self.runs.compactMap { run in
        guard let attachment = run.textual.attachment else {
          return nil
        }
        var environment = environment
        environment.font = run.font ?? environment.font
        return (
          AttachmentKey(
            attachment: attachment,
            font: environment.font
          ),
          attachment.sizeThatFits(proposal, in: environment)
        )
      },
      uniquingKeysWith: { existing, _ in existing }
    )
  }
}

private struct AttachmentKey: Hashable {
  let attachment: AnyAttachment
  let font: Font?
}
