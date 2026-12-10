import ORBCore
import SwiftUI

// MARK: - Transcript auto-follow (shared by Chat and Agent)
//
// Pure decision logic behind the conversation screen's "stay pinned to the
// latest message" behaviour. The view feeds it scroll geometry and performs
// the scrolls it asks for; every rule lives here so it can be unit-tested.

/// The scroll geometry auto-follow needs, read from `onScrollGeometryChange`.
///
/// `top` is the content origin in the scroll view's own coordinates (0 at the
/// top, negative once scrolled down), `contentHeight` the padded transcript,
/// `viewportHeight` the visible height. `sentinelBottom` is where the 1-pt
/// bottom sentinel ends: the transcript minus its bottom padding.
struct ConversationScrollMetrics: Equatable {
    var top: CGFloat
    var contentHeight: CGFloat
    var viewportHeight: CGFloat
    var bottomPadding: CGFloat

    var sentinelBottom: CGFloat { top + contentHeight - bottomPadding }

    init(top: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat, bottomPadding: CGFloat) {
        self.top = top
        self.contentHeight = contentHeight
        self.viewportHeight = viewportHeight
        self.bottomPadding = bottomPadding
    }

    /// `contentOffset` is where the visible rect starts inside the content, so
    /// the content origin sits at its negation in the scroll view's space
    /// (content insets included: at rest the offset is `-inset.top`).
    init(_ geometry: ScrollGeometry, bottomPadding: CGFloat) {
        self.init(
            top: -geometry.contentOffset.y, contentHeight: geometry.contentSize.height,
            viewportHeight: geometry.containerSize.height, bottomPadding: bottomPadding)
    }
}

/// Distinguishes an upward scroll (the content origin moves down) from a
/// growing or collapsing reply. Small wheel ticks add up across follow-scroll
/// corrections; layout shrinkage and window resizing must not count as input.
struct MessageScrollIntent {
    private(set) var previousTop: CGFloat?
    private var previousContentHeight: CGFloat?
    private var previousViewportHeight: CGFloat?
    private(set) var upwardDistance: CGFloat = 0

    mutating func observe(top: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat, threshold: CGFloat) -> Bool {
        guard top.isFinite, contentHeight.isFinite, viewportHeight.isFinite else { return false }
        defer {
            previousTop = top
            previousContentHeight = contentHeight
            previousViewportHeight = viewportHeight
        }
        guard let previousTop, let previousContentHeight, let previousViewportHeight else { return false }
        // At the bottom, collapsing a panel or expanding the window clamps
        // the content origin upward without any wheel input. Discount that
        // layout-driven movement before accumulating manual upward travel.
        let layoutShift =
            max(0, previousContentHeight - contentHeight)
            + max(0, viewportHeight - previousViewportHeight)
        let upwardStep = max(0, top - previousTop - layoutShift)
        // Automatic follow-scrolls move the origin back down between wheel
        // ticks. Only returning to the bottom (or switching sessions) resets.
        upwardDistance += upwardStep
        return upwardDistance > threshold
    }

    mutating func reset() {
        previousTop = nil
        previousContentHeight = nil
        previousViewportHeight = nil
        upwardDistance = 0
    }
}

/// Whether the transcript follows the newest content, and why it stopped.
///
/// Two observation streams, exactly as the former preference keys delivered
/// them: the content top + height (manual-scroll detection through
/// `MessageScrollIntent`, pitfall 47) and the bottom sentinel (re-engage once
/// the user is back within `followThreshold` of the end). Each stream reacts
/// only when its own value changed.
struct ConversationAutoFollow {
    /// Hysteresis: follow within `followThreshold` of the bottom, but stop only
    /// after `unfollowThreshold` of real upward travel, so a large block
    /// rendering and shifting the layout a few points cannot oscillate it.
    static let followThreshold: CGFloat = 80
    static let unfollowThreshold: CGFloat = 200

    private(set) var followsLatest = true
    private(set) var intent = MessageScrollIntent()
    private var lastTop: CGFloat?
    private var lastContentHeight: CGFloat?
    /// Latest sentinel bottom; `.infinity` until measured.
    private(set) var bottomOffset: CGFloat = .infinity

    /// Feeds one geometry reading. Returns true when it detected a manual
    /// upward scroll, so the caller cancels any queued follow-scroll.
    mutating func observe(_ metrics: ConversationScrollMetrics) -> Bool {
        var stoppedFollowing = false
        if metrics.top != lastTop || metrics.contentHeight != lastContentHeight {
            lastTop = metrics.top
            lastContentHeight = metrics.contentHeight
            if intent.observe(
                top: metrics.top, contentHeight: metrics.contentHeight,
                viewportHeight: metrics.viewportHeight, threshold: Self.unfollowThreshold)
            {
                followsLatest = false
                stoppedFollowing = true
            }
        }
        if metrics.sentinelBottom != bottomOffset {
            bottomOffset = metrics.sentinelBottom
            // Content growth moves the sentinel with no user input; only the
            // top observer above ever disengages following.
            if !followsLatest && bottomOffset - metrics.viewportHeight <= Self.followThreshold {
                followsLatest = true
                intent.reset()
            }
        }
        return stoppedFollowing
    }

    /// Jump to latest: follow again and forget accumulated upward travel.
    mutating func jumpToLatest() {
        intent.reset()
        followsLatest = true
    }

    /// Reading something else (a find match) must not be yanked back by follow.
    mutating func pause() {
        followsLatest = false
    }

    /// Session switch: start over, following.
    mutating func reset() {
        followsLatest = true
        intent.reset()
        bottomOffset = .infinity
        lastTop = nil
        lastContentHeight = nil
    }
}

/// Throttle for programmatic follow-scrolls. `scrollTo` forces a full
/// LazyVStack layout, so requests are spaced at least `interval` apart and a
/// burst collapses into one trailing scroll. Dropping it to ~16 ms brings back
/// the streaming stutter users reported.
enum FollowScrollThrottle {
    static let interval: Duration = .milliseconds(33)

    enum Decision: Equatable {
        case scrollNow
        case scrollAfter(Duration)
        /// A trailing scroll is already queued; it will cover this request.
        case alreadyQueued
    }

    static func decide(
        now: ContinuousClock.Instant, lastScroll: ContinuousClock.Instant?,
        hasPendingScroll: Bool
    ) -> Decision {
        guard let lastScroll, now - lastScroll < interval else { return .scrollNow }
        return hasPendingScroll ? .alreadyQueued : .scrollAfter(interval - (now - lastScroll))
    }
}

/// Composite key covering every source of transcript growth during a run:
/// message count, the streaming text, reasoning length (pitfall 35), tool-call
/// count and result length on the last message, optionally its image count,
/// and the activity label. Any change means the view got taller (pitfall 25).
enum ConversationScrollFollowKey {
    static func make(messages: [ChatMessage], activityLabel: String, countsImages: Bool) -> String {
        // Built in typed steps: one array literal with optional chains and a
        // reduce closure exceeds the CI compiler's type-check time limit.
        let last = messages.last
        let calls = last?.toolCalls ?? []
        // Lengths are UTF-8 byte counts: the key only detects change, and a
        // Character count walks every grapheme of the text on each frame.
        var resultLength = 0
        for call in calls { resultLength += call.result?.utf8.count ?? 0 }
        var segments: [String] = []
        segments.append(String(messages.count))
        segments.append(String(last?.content.utf8.count ?? 0))
        segments.append(String(last?.reasoning?.utf8.count ?? 0))
        segments.append(String(calls.count))
        segments.append(String(resultLength))
        if countsImages { segments.append(String(last?.images?.count ?? 0)) }
        segments.append(activityLabel)
        return segments.joined(separator: "|")
    }
}
