import Testing
@testable import MeetingCopilotCore

@Suite("ASRTranscriptFilter")
struct ASRTranscriptFilterTests {
    @Test("Drops empty, pure punctuation, bracketed silence tags, and known silence hallucinations")
    func dropsSilenceNoiseAndHallucinations() {
        let noisyInputs = [
            "",
            "   \n\t ",
            ".",
            "。",
            "...",
            "……",
            ",",
            "?",
            "！",
            "—",
            "·",
            "I.",
            "i",
            "The.",
            "the",
            "A.",
            "An.",
            "[Silence]",
            "(silence)",
            "[BLANK_AUDIO]",
            "<|nospeech|>",
            "[音乐]",
            "Thanks for watching.",
            "Thank you for watching!",
            "感谢观看。",
        ]
        for input in noisyInputs {
            #expect(ASRTranscriptFilter.sanitize(input) == nil, "Expected noise to be filtered: \(input)")
            #expect(ASRTranscriptFilter.isNoise(input))
        }
    }

    @Test("Preserves real short Chinese replies, digits, and English confirmations")
    func preservesRealShortUtterances() {
        let validInputs = [
            "好",
            "对",
            "嗯",
            "是",
            "OK",
            "ok.",
            "Yes",
            "No",
            "1",
            "咁就。",
            "我不太确定，如果是涉及到其他的小程序的事，还是你们",
            "The API returns 200.",
            "I think so.",
        ]
        for input in validInputs {
            #expect(ASRTranscriptFilter.sanitize(input) == input, "Expected valid speech to be kept: \(input)")
            #expect(!ASRTranscriptFilter.isNoise(input))
        }
    }

    @Test("ASRGlossaryReplacer applies CJK and ASCII word-boundary homophone corrections accurately")
    func glossaryReplacerAppliesHomophoneRules() {
        let glossary = """
        东福（常被误识为 东浦、东孚）
        吉拉福（常被误识为 吉拉菲、吉老虎）
        抵现积分（常被误识为 底线积分）
        Apollo（常被误识为 阿波罗、巴洛费）
        O2O（常被误识为 OTO）
        中转业 -> 中转页
        有赞
        """
        let replacer = ASRGlossaryReplacer(glossary: glossary)
        #expect(!replacer.isEmpty)

        let raw = "东浦和东孚那边看吉拉菲的底线积分，通过中转业跳到OTO和photo以及阿波罗配置"
        let fixed = replacer.apply(to: raw)
        #expect(fixed == "东福和东福那边看吉拉福的抵现积分，通过中转页跳到O2O和photo以及Apollo配置")
    }
}
