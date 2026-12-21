import AppKit

// Tests for the tab bar's status items (EndpointStatusStripView). No window is shown.

private func status(_ kind: EndpointStatus.Kind) -> EndpointStatus {
    EndpointStatus(endpointID: epGPU, hostAlias: "gpu-01", sshTarget: "gpu-01", kind: kind, reason: nil)
}

@MainActor
private func testStripRebuildsOnlyOnChange() {
    let strip = EndpointStatusStripView()
    strip.update([status(.connecting)])
    let item = strip.arrangedSubviews.first
    strip.update([status(.connecting)])
    expect(item != nil && strip.arrangedSubviews.first === item, "same status keeps the same view")
    strip.update([status(.signInFailed)])
    expect(strip.arrangedSubviews.count == 1 && strip.arrangedSubviews.first !== item, "new status replaces it")
    strip.update([])
    expectEqual(strip.arrangedSubviews.count, 0, "gone once online")
}

@MainActor
private func testStripItemIsAccessible() {
    let strip = EndpointStatusStripView()
    strip.update([status(.signInFailed)])
    let item = strip.arrangedSubviews.first
    expectEqual(item?.isAccessibilityElement(), true, "exposed to VoiceOver")
    expectEqual(item?.accessibilityLabel(), status(.signInFailed).detail, "reads host, state and next step")
    expectEqual(item?.toolTip, status(.signInFailed).detail, "same text as tooltip")
}

func endpointStatusStripTests() -> [(String, () -> Void)] {
    [
        ("rebuildsOnlyOnChange", { MainActor.assumeIsolated { testStripRebuildsOnlyOnChange() } }),
        ("itemIsAccessible", { MainActor.assumeIsolated { testStripItemIsAccessible() } }),
    ]
}
