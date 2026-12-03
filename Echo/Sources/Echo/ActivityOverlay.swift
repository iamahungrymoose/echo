import SwiftUI
import AppKit

//MARK: - Activity Step Item
public struct ActivityStep: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let label: String
    public var isComplete: Bool = false
    public var isError: Bool = false
    
    public init(label: String, isComplete: Bool = false, isError: Bool = false) {
        self.label = label
        self.isComplete = isComplete
        self.isError = isError
    }
}

//MARK: - Activity Overlay State
@MainActor
public final class ActivityOverlayState: ObservableObject {
    public static let shared = ActivityOverlayState()
    
    @Published public var title: String = "Starting Project Echo"
    @Published public var isShuttingDown: Bool = false
    @Published public var steps: [ActivityStep] = []
    
    public init() {}
    
    public func setSteps(_ newSteps: [String]) {
        steps = newSteps.map { ActivityStep(label: $0) }
    }
    
    public func completeStep(at index: Int) {
        guard index >= 0 && index < steps.count else { return }
        steps[index].isComplete = true
    }
}

//MARK: - Activity Overlay View (Slate & White Spec)
@MainActor
public struct ActivityOverlayView: View {
    @ObservedObject var state: ActivityOverlayState
    
    public init(state: ActivityOverlayState) {
        self.state = state
    }
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
 //Header
            HStack(spacing: 8) {
                Image(systemName: state.isShuttingDown ? "power" : "waveform.badge.mic")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(state.isShuttingDown ? EchoTheme.yellow : EchoTheme.green)
                
                Text(state.isShuttingDown ? "Shutting Down Project Echo" : "Starting Project Echo")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(EchoTheme.onSlate)
                
                Spacer()
                
                ProgressView()
                    .scaleEffect(0.65)
                    .progressViewStyle(CircularProgressViewStyle(tint: EchoTheme.yellow))
            }
            
            Divider()
                .background(EchoTheme.slateLine)
            
 //Steps checklist (live activity transparency)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(state.steps.enumerated()), id: \.element.id) { index, step in
                    HStack(spacing: 8) {
                        if step.isComplete {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(EchoTheme.green)
                        } else if step.isError {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(EchoTheme.errorRed)
                        } else {
                            Circle()
                                .stroke(EchoTheme.onSlateTertiary, lineWidth: 1.5)
                                .frame(width: 10, height: 10)
                        }
                        
                        Text(step.label)
                            .font(.system(size: 11.5, weight: step.isComplete ? .medium : .regular))
                            .foregroundColor(step.isComplete ? EchoTheme.onSlate : EchoTheme.onSlateSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 320)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(EchoTheme.slate.opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}

//MARK: - Activity Overlay Window Controller
@MainActor
public final class ActivityOverlayController {
    public static let shared = ActivityOverlayController()
    
    private var window: HUDPanel?
    
    private init() {}
    
    public func show(isShutdown: Bool = false, steps: [String]) {
        let state = ActivityOverlayState.shared
        state.isShuttingDown = isShutdown
        state.title = isShutdown ? "Shutting Down Project Echo" : "Starting Project Echo"
        state.setSteps(steps)
        
        if window == nil {
            let panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 160))
            let hosting = NSHostingController(rootView: ActivityOverlayView(state: state))
            panel.contentViewController = hosting
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            hosting.view.wantsLayer = true
            hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
            panel.center()
            self.window = panel
        }
        
        window?.alphaValue = 1.0
        window?.orderFront(nil)
    }
    
    public func completeStep(at index: Int) {
        ActivityOverlayState.shared.completeStep(at: index)
    }
    
    public func dismiss(animated: Bool = true, completion: (@Sendable () -> Void)? = nil) {
        guard let win = window else {
            completion?()
            return
        }
        
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                win.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    win.orderOut(nil)
                    self?.window = nil
                    completion?()
                }
            })
        } else {
            win.orderOut(nil)
            self.window = nil
            completion?()
        }
    }
}
