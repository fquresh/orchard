import OrchCore
import Testing

// Synthetic text only. Each path and name is invented.

@Suite("ProgressText")
struct ProgressTextTests {
    static let cwd = "/Users/dev/src/demo-api"

    // MARK: Cut

    @Test("cut keeps a short text and cuts a long one with an ellipsis inside the limit")
    func cutBasics() {
        #expect(ProgressText.cut("abc", maxCharacters: 5) == "abc")
        #expect(ProgressText.cut("abcde", maxCharacters: 5) == "abcde")
        #expect(ProgressText.cut("abcdef", maxCharacters: 4) == "abc\u{2026}")
        #expect(ProgressText.cut("ab   cdef", maxCharacters: 4) == "ab\u{2026}")
        #expect(ProgressText.cut("abc", maxCharacters: 0) == "")
        #expect(ProgressText.cut("abc", maxCharacters: -3) == "")
        #expect(ProgressText.cut("abcdef", maxCharacters: 1) == "\u{2026}")
    }

    @Test("cut never splits an emoji sequence, a flag or a CJK character")
    func cutGraphemes() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let text = String(repeating: family, count: 5)
        let cut = ProgressText.cut(text, maxCharacters: 3)
        #expect(cut == family + family + "\u{2026}")
        #expect(cut.count == 3)

        let flags = "\u{1F1EF}\u{1F1F5}\u{1F1FA}\u{1F1F8}\u{1F1EB}\u{1F1F7}"
        #expect(ProgressText.cut(flags, maxCharacters: 2) == "\u{1F1EF}\u{1F1F5}\u{2026}")

        let cjk = "日本語のテキストです"
        #expect(ProgressText.cut(cjk, maxCharacters: 4) == "日本語\u{2026}")
        let accent = "e\u{301}e\u{301}e\u{301}e\u{301}"
        let shortAccent = ProgressText.cut(accent, maxCharacters: 3)
        #expect(shortAccent == "e\u{301}e\u{301}\u{2026}")
        #expect(shortAccent.unicodeScalars.count == 5)

        let skin = "\u{1F44D}\u{1F3FD}"
        #expect(ProgressText.cut(String(repeating: skin, count: 4), maxCharacters: 2) == skin + "\u{2026}")
    }

    @Test("oneLine folds white space and control characters")
    func oneLine() {
        #expect(ProgressText.oneLine("  a\n\tb \u{0}c\r\n") == "a b c")
        #expect(ProgressText.oneLine("\n\n") == "")
        #expect(ProgressText.oneLine("x\u{202E}y") == "x y")
    }

    // MARK: Markdown

    @Test("plainText strips headings, emphasis, code spans, links and images")
    func markdownInline() {
        let text = "# Title\n\nSome **bold** and *it* and `code` and [link](https://example.com) and ![img](a.png)."
        #expect(ProgressText.plainText(text) == "Title\nSome bold and it and code and link and img.")
        #expect(ProgressText.plainText("***both*** and __strong__ and _em_") == "both and strong and em")
        #expect(ProgressText.plainText("~~old~~ new") == "old new")
        #expect(ProgressText.plainText("\\*not emphasis\\*") == "*not emphasis*")
        #expect(ProgressText.plainText("see <https://example.com/x> now") == "see https://example.com/x now")
        #expect(ProgressText.plainText("a<br>b") == "a b")
        #expect(ProgressText.plainText("[ref link][1] here") == "ref link here")
        #expect(ProgressText.plainText("[nested [x]](u)") == "nested [x]")
        #expect(ProgressText.plainText("``a ` b``") == "a ` b")
        #expect(ProgressText.plainText("## Closed heading ##") == "Closed heading")
    }

    @Test("plainText keeps underscores inside words and lone marks")
    func markdownWordMarks() {
        #expect(ProgressText.plainText("use my_var_name and `__init__.py`") == "use my_var_name and __init__.py")
        #expect(ProgressText.plainText("snake_case_name stays") == "snake_case_name stays")
        #expect(ProgressText.plainText("2 * 3 * 4") == "2 * 3 * 4")
        #expect(ProgressText.plainText("a ** b") == "a ** b")
        #expect(ProgressText.plainText("price_*") == "price_*")
        #expect(ProgressText.plainText("`unclosed code") == "`unclosed code")
        #expect(ProgressText.plainText("#hashtag") == "#hashtag")
    }

    @Test("plainText handles lists, quotes, rules, tables and task boxes")
    func markdownBlocks() {
        #expect(ProgressText.plainText("- one\n- two\n* three\n+ four\n1. five\n2) six") == "one\ntwo\nthree\nfour\nfive\nsix")
        #expect(ProgressText.plainText("> quoted\n> > deeper") == "quoted deeper")
        #expect(ProgressText.plainText("above\n\n---\n\nbelow") == "above\nbelow")
        #expect(ProgressText.plainText("| a | b |\n|---|:-:|\n| 1 | 2 |") == "a | b\n1 | 2")
        #expect(ProgressText.plainText("| a |\n| b |") == "a\nb")
        #expect(ProgressText.plainText("- [x] done item\n- [ ] open item") == "done item\nopen item")
        #expect(ProgressText.plainText("line one\nline two\n\nnext para") == "line one line two\nnext para")
    }

    @Test("plainText keeps the text of a code fence and drops the fence lines")
    func markdownFences() {
        #expect(ProgressText.plainText("Before\n```swift\nlet x = **1**\n```\nAfter") == "Before\nlet x = **1**\nAfter")
        #expect(ProgressText.plainText("~~~\ncode\n~~~") == "code")
        #expect(ProgressText.plainText("```\nunclosed fence") == "unclosed fence")
    }

    // MARK: Sentences

    @Test("firstSentence stops at the end of the first sentence")
    func sentences() {
        #expect(ProgressText.firstSentence("Fixed the bug in Login.swift. Next I run the tests.") == "Fixed the bug in Login.swift.")
        #expect(ProgressText.firstSentence("Version 2.5 is out! Yes.") == "Version 2.5 is out!")
        #expect(ProgressText.firstSentence("Is it done? Maybe.") == "Is it done?")
        #expect(ProgressText.firstSentence("Use a tool, e.g. grep. Then stop.") == "Use a tool, e.g. grep.")
        #expect(ProgressText.firstSentence("Ask A. Smith now. Then go.") == "Ask A. Smith now.")
        #expect(ProgressText.firstSentence("It works (mostly.) Next.") == "It works (mostly.)")
        #expect(ProgressText.firstSentence("No end mark here") == "No end mark here")
        #expect(ProgressText.firstSentence("修正しました。次はテストです。") == "修正しました。")
        #expect(ProgressText.firstSentence("完成！下一步") == "完成！")
        #expect(ProgressText.firstSentence("\n\nFirst line\nSecond line") == "First line")
        #expect(ProgressText.firstSentence("") == "")
        #expect(ProgressText.firstSentence("Wait...what? ok") == "Wait...what?")
    }

    @Test("update gives the first sentence of the body, as plain text, at most 160 characters")
    func update() {
        #expect(ProgressText.update("## Summary\n\nI **fixed** the [login](u) test. More text.") == "I fixed the login test.")
        #expect(ProgressText.update("## Only a heading") == "Only a heading")
        #expect(ProgressText.update("- First item. Second.\n- next") == "First item.")
        let long = String(repeating: "word ", count: 100)
        let cut = ProgressText.update(long)
        #expect(cut.count == AgentProgress.Limits.updateCharacters)
        #expect(cut.hasSuffix("\u{2026}"))
        #expect(ProgressText.update("") == "")
    }

    @Test("prompt gives one line of plain text, at most 200 characters")
    func prompt() {
        #expect(ProgressText.prompt("Fix the **login** test\nin `demo-api`") == "Fix the login test in demo-api")
        let long = String(repeating: "数", count: 300)
        #expect(ProgressText.prompt(long).count == AgentProgress.Limits.promptCharacters)
    }

    // MARK: Steps

    @Test("each harness has its tool names in a family")
    func families() {
        let cases: [(String, ToolFamily)] = [
            ("Read", .read), ("read", .read), ("read_file", .read), ("view", .read), ("read_many_files", .read),
            ("Edit", .edit), ("MultiEdit", .edit), ("replace", .edit), ("apply_patch", .edit), ("patch", .edit),
            ("search_replace", .edit), ("edit_file", .edit), ("NotebookEdit", .edit),
            ("Write", .write), ("write_file", .write), ("create_file", .write),
            ("Bash", .shell), ("bash", .shell), ("shell", .shell), ("exec_command", .shell), ("run_shell_command", .shell),
            ("terminal", .shell), ("run_terminal_command", .shell), ("run_command", .shell), ("local_shell", .shell),
            ("Grep", .search), ("Glob", .search), ("ls", .search), ("list_dir", .search), ("search_files", .search),
            ("grep_search", .search), ("find", .search),
            ("WebFetch", .fetch), ("web_fetch", .fetch), ("WebSearch", .webSearch), ("google_web_search", .webSearch),
            ("TodoWrite", .plan), ("TaskCreate", .plan), ("TaskUpdate", .plan), ("update_plan", .plan), ("write_todos", .plan),
            ("todo", .plan), ("todo_list", .plan), ("todo_write", .plan), ("update_steps", .plan),
            ("AskUserQuestion", .ask), ("ask_user", .ask), ("clarify", .ask),
            ("Task", .subagent), ("Agent", .subagent), ("delegate_task", .subagent), ("spawn_subagent", .subagent),
            ("mcp__github__create_issue", .other), ("Skill", .other), ("", .other),
        ]
        for (name, family) in cases {
            #expect(ProgressText.family(ofTool: name) == family, "tool \(name)")
        }
    }

    @Test("step phrases for Claude Code tools")
    func claudePhrases() throws {
        func phrase(_ tool: String, _ json: String) throws -> String {
            ProgressText.stepPhrase(tool: tool, input: try JSONValue.parse(json), cwd: Self.cwd)
        }
        #expect(try phrase("Edit", #"{"file_path":"/Users/dev/src/demo-api/Sources/App/Login.swift"}"#) == "Editing Sources/App/Login.swift")
        #expect(try phrase("Write", #"{"file_path":"/tmp/other/notes.md","content":"x"}"#) == "Writing /tmp/other/notes.md")
        #expect(try phrase("Read", #"{"file_path":"/Users/dev/src/demo-api/README.md"}"#) == "Reading README.md")
        #expect(try phrase("Bash", #"{"command":"./scripts/test.sh"}"#) == "Running ./scripts/test.sh")
        #expect(try phrase("Bash", #"{"command":"cd /Users/dev/src/demo-api && swift build\nsecond"}"#) == "Running swift build second")
        #expect(try phrase("Grep", #"{"pattern":"TODO"}"#) == "Searching for TODO")
        #expect(try phrase("WebFetch", #"{"url":"https://docs.example.com/a/b?c"}"#) == "Fetching docs.example.com")
        #expect(try phrase("WebSearch", #"{"query":"swift testing"}"#) == "Searching the web for swift testing")
        #expect(try phrase("TodoWrite", #"{"todos":[]}"#) == "Updating the plan")
        #expect(try phrase("Task", #"{"description":"Find the parser"}"#) == "Running a subagent: Find the parser")
        #expect(try phrase("AskUserQuestion", "{}") == "Asking a question")
        #expect(try phrase("ExitPlanMode", "{}") == "Presenting a plan")
        #expect(try phrase("mcp__github__create_issue", "{}") == "Using github create_issue")
        #expect(try phrase("Skill", #"{"skill":"x"}"#) == "Using Skill")
        #expect(ProgressText.stepPhrase(tool: "Bash", input: nil, cwd: nil) == "Running a command")
        #expect(ProgressText.stepPhrase(tool: "Edit", input: .string("bad"), cwd: nil) == "Editing files")
    }

    @Test("step phrases for the tools of other harnesses")
    func otherPhrases() throws {
        func phrase(_ tool: String, _ json: String) throws -> String {
            ProgressText.stepPhrase(tool: tool, input: try JSONValue.parse(json), cwd: Self.cwd)
        }
        // omp and pi
        #expect(try phrase("read", #"{"path":"src/main.ts"}"#) == "Reading src/main.ts")
        #expect(try phrase("bash", #"{"command":"npm test"}"#) == "Running npm test")
        #expect(try phrase("edit", #"{"path":"/Users/dev/src/demo-api/src/a.ts","edits":[]}"#) == "Editing src/a.ts")
        // Codex
        #expect(try phrase("exec_command", #"{"cmd":"cargo test"}"#) == "Running cargo test")
        #expect(try phrase("shell", #"{"command":["bash","-lc","cargo build"]}"#) == "Running cargo build")
        #expect(try phrase("shell", #"{"command":["ls","-la"]}"#) == "Running ls -la")
        #expect(try phrase("apply_patch", #"{"input":"*** Begin Patch\n*** Update File: src/lib.rs\n@@"}"#) == "Editing src/lib.rs")
        #expect(try phrase("update_plan", #"{"plan":[]}"#) == "Updating the plan")
        // Gemini CLI
        #expect(try phrase("run_shell_command", #"{"command":"go test ./..."}"#) == "Running go test ./...")
        #expect(try phrase("replace", #"{"file_path":"/Users/dev/src/demo-api/main.go"}"#) == "Editing main.go")
        // Hermes
        #expect(try phrase("terminal", #"{"command":"pytest -q"}"#) == "Running pytest -q")
        #expect(try phrase("search_files", #"{"query":"login"}"#) == "Searching for login")
        // Antigravity CLI
        #expect(try phrase("run_command", #"{"CommandLine":"make test"}"#) == "Running make test")
        #expect(try phrase("edit_file", #"{"Path":"/Users/dev/src/demo-api/a.py"}"#) == "Editing a.py")
        // Grok CLI
        #expect(try phrase("run_terminal_command", #"{"command":"bun test"}"#) == "Running bun test")
        #expect(try phrase("list_dir", #"{"path":"/Users/dev/src/demo-api/src"}"#) == "Listing src")
        // Unknown tool
        #expect(try phrase("frobnicate", "{}") == "Using frobnicate")
    }

    @Test("a long argument is cut, and a path equal to the cwd is a dot")
    func longArguments() throws {
        let long = String(repeating: "x", count: 300)
        let step = ProgressText.stepPhrase(tool: "Bash", input: .object(["command": .string(long)]), cwd: nil)
        #expect(step.count == "Running ".count + ProgressText.stepArgumentCharacters)
        #expect(ProgressText.displayPath(Self.cwd, cwd: Self.cwd) == ".")
        #expect(ProgressText.displayPath(Self.cwd + "/a", cwd: Self.cwd + "/") == "a")
        #expect(ProgressText.displayPath("/Users/dev/src/demo-api-2/a", cwd: Self.cwd) == "/Users/dev/src/demo-api-2/a")
    }

    @Test("several open calls of one family give a count")
    func groupedPhrases() throws {
        let read: (name: String, input: JSONValue?) = ("Read", .object(["file_path": .string("/a")]))
        #expect(ProgressText.stepPhrase(tools: [read, read, read, read], cwd: nil) == "Reading 4 files")
        let bash: (name: String, input: JSONValue?) = ("Bash", .object(["command": .string("make")]))
        #expect(ProgressText.stepPhrase(tools: [read, bash], cwd: nil) == "Running make")
        #expect(ProgressText.stepPhrase(tools: [bash, bash], cwd: nil) == "Running 2 commands")
        #expect(ProgressText.stepPhrase(tools: [read], cwd: nil) == "Reading /a")
        #expect(ProgressText.stepPhrase(tools: [], cwd: nil) == nil)
        #expect(ProgressText.approvalPhrase(tool: "Bash") == "Waiting for approval: Bash")
        #expect(ProgressText.approvalPhrase(tool: nil) == "Waiting for approval")
        #expect(ProgressText.thinkingPhrase == "Thinking")
    }

    @Test("the files of a patch")
    func patchTargets() {
        let patch = "*** Begin Patch\n*** Update File: a.rs\n@@\n*** Add File: b.rs\n+x\n*** Update File: a.rs\n*** End Patch"
        #expect(ProgressText.patchTargets(patch) == ["a.rs", "b.rs"])
        #expect(ProgressText.patchTargets("no patch") == [])
    }
}
