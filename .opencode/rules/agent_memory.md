# 🎯 FocusIn 專案 Agent 開工核心準則 (FocusIn Agent Directive)
> ⚠️ **所有 Agent (OpenCode / Claude / Cursor / Windsurf) 必讀核心約束：**
> 1. **產品設計與技術方案先行**：
>    - 任何新功能必須先進行產品設計思考，評估是否需要構建 Demo 原型。
>    - 正式編碼前，產出結構清晰的技術方案檔案 (`TECH_PROPOSAL.txt` 或 `<feature>_proposal.txt`)。
> 2. **每次開工前，優先查閱專案記憶庫**：
>    - 閱讀 `AGENT_MEMORY.md` 與 shared memory：掌握架構約定、技術棧規範、過往失敗方案與踩坑記錄。
> 3. **改動前編寫測試與 AI 自主重複測試**：
>    - 每次修改功能前，必須先編寫或更新相關測試用例。
>    - 程式碼實作完成後，AI 必須自主重複運行測試指令，確保 100% 通過無回歸後方可交付，並準備人工驗證步驟。
> 4. **Git 工具與版本回溯規範 (Git Tools & Version Rollback)**：
>    - **每次改動必須 Git Commit**：每完成一個獨立功能或 Bug 修復，必須立即執行清楚語意的 `git commit`。
>    - **便利隨時回溯歷史版本 (Convenience to Check Back Versions)**：確保使用者與 Agent 可隨時利用 `git log`、`git diff` 檢視歷史變更，並在需要時透過 `git checkout / restore` 安全回退版本。
> 5. **重要決策自動記入歷程時間軸**：
>    - 每完成一輪重要決策、找到 bug 根因、確認架構選擇，自動寫入 `AGENT_MEMORY.md`（標記來源 Agent）。
> 6. **長期高價值原則**：
>    - 不要記瑣碎對話，只存長期有用知識。

# 🧠 AGENT MEMORY MANDATORY INSTRUCTION
> **CRITICAL WORKFLOW RULE FOR ALL CODING AGENTS (OpenCode, Claude Code, Cursor, Windsurf, Copilot):**
> 1. **BEFORE executing tasks or generating code**: ALWAYS inspect and read `AGENT_MEMORY.md` in the project root.
>    Review what previous agents did, active architectural decisions, and known gotchas.
> 2. **AFTER completing tasks or making design choices**: Log your actions into the Episodic Action Timeline in `AGENT_MEMORY.md`.
