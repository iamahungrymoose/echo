import AppKit
import AVFoundation

///Plays the tip-jar "crunch" sound effect, bundled as a real SPM resource
///(Echo/Sources/Echo/Resources/tacocrunch.mp3) rather than embedded as a
///base64 string or looked up via hardcoded machine-specific paths.
///
@MainActor
public final class TacoSoundPlayer {
    public static let shared = TacoSoundPlayer()

 //Retained for playback duration to avoid premature ARC deallocation.
    private var audioPlayer: AVAudioPlayer?
    private var sound: NSSound?

    private init() {}

 ///Plays the taco crunch sound effect, falling back to a system sound
 ///if the bundled asset can't be loaded for any reason.
    public func playCrunch() {
        if let url = Bundle.module.url(forResource: "tacocrunch", withExtension: "mp3"),
           let player = try? AVAudioPlayer(contentsOf: url) {
            audioPlayer = player
            audioPlayer?.volume = 1.0
            audioPlayer?.prepareToPlay()
            audioPlayer?.play()
            return
        }

 //Fallback to a system sound if the bundled asset is ever missing.
        sound = NSSound(named: "Pop")
        sound?.play()
    }
}
