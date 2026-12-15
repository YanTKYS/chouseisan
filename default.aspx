<%@ Page Language="C#" %>
<%@ Import Namespace="System.IO" %>
<%@ Import Namespace="System.Collections.Generic" %>
<%@ Import Namespace="System.Web.Script.Serialization" %>
<%@ Import Namespace="System.Text" %>
<%@ Import Namespace="System.DirectoryServices.AccountManagement" %>
<%@ Import Namespace="System.Text.RegularExpressions" %>
<%-- Copyright (c) 2026 YanTKYS. Licensed under the MIT License; see the LICENSE file distributed with this software. Third-party software (jQuery) is not covered by this notice and keeps its own license. --%>

<script runat="server">
    // =============================================================================
    // メンバ変数: HTML側で利用するため public で定義
    // =============================================================================
    public string UserDisplayName = "";

    // =============================================================================
    // 定数・静的メンバ
    // =============================================================================
    // データファイルの読み書きを直列化するロック。
    // 以前は lock(string.Intern(path)) だったが、インターンされた文字列は
    // プロセス終了まで解放されずイベントIDごとに蓄積するため、単一ロックに統一。
    private static readonly object DataFileLock = new object();

    private static readonly Regex EventIdPattern = new Regex(@"^evt[0-9a-f]{32}$");

    private const int OrganizerCommentMaxLength = 1000;

    private const string DataDirVirtualPath = "../chouseisan/data/";

    // =============================================================================
    // データクラス定義
    // =============================================================================
    public class EventData
    {
        public string id { get; set; }
        public string title { get; set; }
        // 主催者コメント（イベント単位の補足説明）。参加者ごとの Participant.comment とは別。
        // 未入力、またはこの項目が無い既存データでは null。
        public string organizerComment { get; set; }
        public bool locked { get; set; }
        public List<string> dates { get; set; }
        public List<Participant> participants { get; set; }
        public string creatorLoginId { get; set; }
    }

    public class Participant
    {
        public string name { get; set; }
        public List<int> answers { get; set; }
        public string comment { get; set; }
    }

    // クライアントへそのまま表示してよいメッセージを持つ例外。
    // これ以外の例外は内部情報を含む可能性があるため、汎用メッセージに置き換える。
    private class AppException : Exception
    {
        public AppException(string message) : base(message) { }
    }

    // =============================================================================
    // バックエンド処理
    // =============================================================================
    protected void Page_Load(object sender, EventArgs e)
    {
        // Request["mode"] は QueryString → Form → Cookies の順に探すため、
        // 他アプリが残した "mode" という名前のCookieで通常表示が壊れる。
        // API呼び出しは必ずクエリ文字列でmodeを渡すため、そこだけを見る。
        string mode = Request.QueryString["mode"];

        // 通常アクセス時 (HTML表示)
        if (string.IsNullOrEmpty(mode))
        {
            InitUserDisplayName();
            return;
        }

        // API処理 (AJAX)
        HandleApiRequest(mode);
    }

    // ログインユーザーの表示名をADから解決し、セッションにキャッシュする
    private void InitUserDisplayName()
    {
        if (Session["UserDisplayName"] != null)
        {
            UserDisplayName = (string)Session["UserDisplayName"];
            return;
        }

        string loginId = User.Identity.Name;
        if (string.IsNullOrEmpty(loginId)) return;

        try
        {
            using (PrincipalContext ctx = new PrincipalContext(ContextType.Domain))
            using (UserPrincipal user = UserPrincipal.FindByIdentity(ctx, loginId))
            {
                UserDisplayName = (user != null && !string.IsNullOrEmpty(user.DisplayName))
                    ? user.DisplayName
                    : loginId;
            }
        }
        catch
        {
            UserDisplayName = loginId;
        }
        Session["UserDisplayName"] = UserDisplayName;
    }

    private void HandleApiRequest(string mode)
    {
        Response.ContentType = "application/json";
        Response.ContentEncoding = Encoding.UTF8;
        Response.Cache.SetCacheability(HttpCacheability.NoCache);

        // 応答は各 mode の処理が正常終了した後に一度だけ書き出す。
        // (処理途中で例外が発生しても、成功JSONとエラーJSONが混在しない)
        try
        {
            RequireHttpMethod(mode);

            switch (mode)
            {
                case "create": WriteJson(CreateEvent()); break;
                case "load":   WriteJson(LoadEvent());   break;
                case "update": WriteJson(UpdateAnswer()); break;
                case "lock":   WriteJson(LockEvent());   break;
                case "delete": WriteJson(DeleteEvent()); break;
                default: throw new AppException("不正なリクエストです。");
            }
        }
        catch (AppException ex)
        {
            WriteJson(new { status = "error", msg = ex.Message });
        }
        catch (Exception)
        {
            WriteJson(new { status = "error", msg = "サーバー処理中にエラーが発生しました。" });
        }

        Response.Flush();
        Response.SuppressContent = true;
        Context.ApplicationInstance.CompleteRequest();
    }

    private void RequireHttpMethod(string mode)
    {
        bool requiresPost = (mode == "create" || mode == "update" || mode == "lock" || mode == "delete");
        bool requiresGet  = (mode == "load");
        if (requiresPost && Request.HttpMethod != "POST") throw new AppException("Method Not Allowed.");
        if (requiresGet  && Request.HttpMethod != "GET")  throw new AppException("Method Not Allowed.");
    }

    // ---------------------------------------------------------
    // 各API処理
    // ---------------------------------------------------------
    private object CreateEvent()
    {
        string title = Request["title"];
        if (string.IsNullOrWhiteSpace(title)) throw new AppException("イベント名を入力してください。");

        List<string> dates = ParseDates(Request["dates"]);
        if (dates.Count == 0) throw new AppException("候補日程を入力してください。");

        string organizerComment = ParseOrganizerComment(Request["organizerComment"]);

        string eventId = "evt" + Guid.NewGuid().ToString("N");
        var newEvent = new EventData
        {
            id = eventId,
            title = title.Trim(),
            organizerComment = organizerComment,
            locked = false,
            dates = dates,
            participants = new List<Participant>(),
            creatorLoginId = User.Identity.Name
        };

        string path = GetEventPath(eventId);
        lock (DataFileLock)
        {
            SaveJson(path, newEvent);
        }
        return new { status = "ok", id = eventId };
    }

    private object LoadEvent()
    {
        string path = GetEventPath(Request["id"]);
        EventData eventData;
        lock (DataFileLock)
        {
            eventData = ReadEvent(path);
        }
        return new
        {
            id = eventData.id,
            title = eventData.title,
            organizerComment = eventData.organizerComment,
            locked = eventData.locked,
            dates = eventData.dates,
            participants = eventData.participants,
            isOwner = IsOwner(eventData)
        };
    }

    private object UpdateAnswer()
    {
        string path = GetEventPath(Request["id"]);

        string name = Request["name"];
        if (string.IsNullOrWhiteSpace(name)) throw new AppException("氏名を入力してください。");
        name = name.Trim();

        string comment = Request["comment"];
        if (comment != null) comment = comment.Trim();

        lock (DataFileLock)
        {
            EventData eventData = ReadEvent(path);
            if (eventData.locked) throw new AppException("このイベントは既に締め切られています。");

            List<int> answers = ParseAnswers(Request["answers"], eventData.dates.Count);

            Participant person = eventData.participants.Find(
                p => p.name != null && p.name.Trim() == name);
            if (person != null)
            {
                person.answers = answers;
                person.comment = comment;
            }
            else
            {
                eventData.participants.Add(new Participant { name = name, answers = answers, comment = comment });
            }

            SaveJson(path, eventData);
        }
        return new { status = "ok" };
    }

    private object LockEvent()
    {
        string path = GetEventPath(Request["id"]);
        lock (DataFileLock)
        {
            EventData eventData = ReadEvent(path);
            RequireOwner(eventData);
            if (!eventData.locked)
            {
                eventData.locked = true;
                SaveJson(path, eventData);
            }
        }
        return new { status = "ok" };
    }

    private object DeleteEvent()
    {
        string path = GetEventPath(Request["id"]);
        lock (DataFileLock)
        {
            EventData eventData = ReadEvent(path);
            RequireOwner(eventData);
            File.Delete(path);
        }
        return new { status = "ok" };
    }

    // ---------------------------------------------------------
    // 入力パース・検証
    // ---------------------------------------------------------
    private static List<string> ParseDates(string rawDates)
    {
        var dates = new List<string>();
        if (string.IsNullOrEmpty(rawDates)) return dates;

        foreach (string line in rawDates.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
        {
            string date = line.Trim();
            if (date.Length > 0) dates.Add(date);
        }
        return dates;
    }

    // 主催者コメント：改行は保持し、前後の空白を除く。未入力・空白のみは null（保存しない）。
    private static string ParseOrganizerComment(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;

        string comment = raw.Replace("\r\n", "\n").Replace('\r', '\n').Trim();
        if (comment.Length > OrganizerCommentMaxLength)
            throw new AppException("主催者コメントは" + OrganizerCommentMaxLength + "文字以内で入力してください。");
        return comment;
    }

    private static List<int> ParseAnswers(string rawAnswers, int expectedCount)
    {
        if (string.IsNullOrWhiteSpace(rawAnswers)) throw new AppException("回答を選択してください。");

        var answers = new List<int>();
        foreach (string s in rawAnswers.Split(','))
        {
            int v;
            if (!int.TryParse(s.Trim(), out v) || v < 0 || v > 2)
                throw new AppException("回答の値が不正です。");
            answers.Add(v);
        }
        if (answers.Count != expectedCount) throw new AppException("回答数が候補日数と一致しません。");
        return answers;
    }

    // ---------------------------------------------------------
    // データアクセス
    // ---------------------------------------------------------
    private string GetEventPath(string id)
    {
        if (string.IsNullOrEmpty(id) || !EventIdPattern.IsMatch(id)) throw new AppException("Invalid event ID.");

        string dataDir = Server.MapPath(DataDirVirtualPath);
        if (!Directory.Exists(dataDir)) Directory.CreateDirectory(dataDir);
        return Path.Combine(dataDir, id + ".json");
    }

    // イベントJSONを読み込む。欠損しているコレクションは空で初期化する
    private static EventData ReadEvent(string path)
    {
        if (!File.Exists(path)) throw new AppException("イベントが見つかりません。");

        string json = File.ReadAllText(path, Encoding.UTF8);
        EventData eventData = new JavaScriptSerializer().Deserialize<EventData>(json);
        if (eventData == null) throw new AppException("イベントデータを読み込めません。");

        if (eventData.dates == null) eventData.dates = new List<string>();
        if (eventData.participants == null) eventData.participants = new List<Participant>();
        return eventData;
    }

    private static void SaveJson(string path, object data)
    {
        File.WriteAllText(path, new JavaScriptSerializer().Serialize(data), Encoding.UTF8);
    }

    // ---------------------------------------------------------
    // 権限・応答
    // ---------------------------------------------------------
    // 作成者本人か判定する。creatorLoginId 未設定の旧データは全員を所有者として扱う
    private bool IsOwner(EventData eventData)
    {
        return string.IsNullOrEmpty(eventData.creatorLoginId)
            || string.Equals(eventData.creatorLoginId, User.Identity.Name, StringComparison.OrdinalIgnoreCase);
    }

    private void RequireOwner(EventData eventData)
    {
        if (!IsOwner(eventData)) throw new AppException("この操作を行う権限がありません。");
    }

    private void WriteJson(object data)
    {
        Response.Write(new JavaScriptSerializer().Serialize(data));
    }
</script>

<!--
=============================================================================
 フロントエンド画面
=============================================================================
-->
<!DOCTYPE html>
<html lang="ja">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>調整さん - 庁内日程調整ツール</title>
    <!-- jQueryパス: 指定の通り -->
    <script src="./common/jquery-3.6.0.min.js"></script>
    <style>
        body { font-family: "Meiryo", "Hiragino Kaku Gothic ProN", sans-serif; background: #f4f4f4; padding: 20px; color: #333; }
        .container { max-width: 800px; margin: 0 auto; background: #fff; padding: 30px; border-radius: 8px; box-shadow: 0 4px 10px rgba(0,0,0,0.1); }

        /* ヘッダー */
        .app-header { border-bottom: 2px solid #007bff; padding-bottom: 15px; margin-bottom: 30px; display: flex; align-items: baseline; flex-wrap: wrap; }
        .logo-main { font-size: 32px; font-weight: bold; color: #007bff; margin-right: 15px; letter-spacing: 0.05em; }
        .logo-sub { font-size: 16px; color: #666; font-weight: normal; }

        /* ログインユーザー表示 */
        .login-info { margin-left: auto; font-size: 14px; color: #555; background: #eee; padding: 5px 10px; border-radius: 4px; }

        h2 { font-size: 20px; margin-bottom: 15px; border-left: 5px solid #007bff; padding-left: 10px; color: #444; }

        label { display: block; margin-top: 20px; font-weight: bold; font-size: 14px; }
        input[type="text"], textarea { width: 100%; padding: 10px; margin-top: 5px; box-sizing: border-box; border: 1px solid #ccc; border-radius: 4px; font-size: 16px; }
        button { padding: 12px 24px; border: none; border-radius: 4px; cursor: pointer; font-size: 16px; color: white; margin-top: 25px; transition: opacity 0.2s; }
        button:hover { opacity: 0.9; }
        button:disabled { opacity: 0.6; cursor: default; }

        .btn-primary { background: #007bff; }
        .btn-lock { background: #28a745; margin-left: 10px; font-size: 14px; padding: 8px 16px; }
        .btn-delete { background: #dc3545; margin-left: 10px; font-size: 14px; padding: 8px 16px; }

        .admin-area { margin-top: 50px; padding-top: 20px; border-top: 1px dashed #ddd; text-align: right; }

        table { width: 100%; border-collapse: collapse; margin-top: 20px; font-size: 14px; }
        th, td { border: 1px solid #ddd; padding: 10px; text-align: center; }
        th { background: #f8f9fa; font-weight: bold; }
        .symbol-ok { color: #d9534f; font-weight: bold; font-size: 1.2em; }
        .symbol-tri { color: #f0ad4e; font-weight: bold; font-size: 1.2em; }
        .symbol-ng { color: #0275d8; font-weight: bold; font-size: 1.2em; }

        .hidden { display: none; }
        .input-area { background: #eef2f7; padding: 20px; border-radius: 6px; margin-top: 30px; }
        .share-url-box { background: #f0f0f0; padding: 10px; border-radius: 4px; word-break: break-all; font-family: monospace; color: #007bff; }
        .copy-btn { margin-top: 6px; padding: 4px 12px; font-size: 12px; background: #007bff; color: white; border: none; border-radius: 4px; cursor: pointer; }
        .copy-btn:hover { background: #0056b3; }
        .copy-btn.copied { background: #28a745; }
        .organizer-comment { background: #f8f9fa; border-left: 4px solid #007bff; border-radius: 4px; padding: 10px 14px; margin: 0 0 20px; }
        .organizer-comment-title { font-size: 13px; font-weight: bold; color: #495057; margin-bottom: 4px; }
        .organizer-comment-body { font-size: 14px; line-height: 1.6; white-space: pre-wrap; overflow-wrap: anywhere; word-break: break-word; }
        .locked-banner { background: #495057; color: white; padding: 12px 18px; border-radius: 4px; margin: 0 0 20px; font-weight: bold; text-align: center; font-size: 15px; }

        th:first-child, td:first-child { position: sticky; left: 0; z-index: 1; }
        th:first-child { background: #f8f9fa; }
        td:first-child { background: #fff; }
        .toast { position: fixed; bottom: 28px; left: 50%; transform: translateX(-50%); background: #323232; color: #fff; padding: 10px 24px; border-radius: 20px; font-size: 14px; opacity: 0; transition: opacity 0.3s; pointer-events: none; z-index: 9999; white-space: nowrap; }
        .toast.show { opacity: 1; }
        .inline-confirm { background: #fff3cd; border: 1px solid #ffc107; border-radius: 4px; padding: 12px 14px; margin-top: 10px; text-align: left; }
        .inline-confirm p { margin: 0 0 10px; font-size: 13px; color: #856404; }
        .btn-confirm-yes, .btn-confirm-cancel { padding: 5px 14px; font-size: 13px; border: none; border-radius: 4px; cursor: pointer; color: white; margin-top: 0; }
        .btn-confirm-cancel { background: #6c757d; margin-left: 8px; }

        /* ---------------------------------------------------------
           出欠一覧・回答欄（参加者×候補日、候補日×回答の二軸表示）
           濃紺の地に白の文字。選択した交点だけ黄に反転し、文字は濃紺にする。
           状態は記号と文字でも示し、色だけに頼らない。
           --------------------------------------------------------- */
        .sr-only { position: absolute; width: 1px; height: 1px; padding: 0; margin: -1px; overflow: hidden; clip: rect(0,0,0,0); white-space: nowrap; border: 0; }
        .kiku-panel { background: #171931; color: #faf9ff; border-radius: 6px; padding: 12px; margin-top: 20px; }
        .kiku-num { font-variant-numeric: tabular-nums; }

        /* 出欠一覧 */
        #table-container { overflow-x: auto; }
        table.kiku-matrix { width: 100%; margin-top: 0; border-collapse: separate; border-spacing: 2px; background: #0d0e1f; color: #faf9ff; font-size: 14px; font-variant-numeric: tabular-nums; }
        table.kiku-matrix caption { caption-side: top; text-align: left; padding: 0 2px 8px; font-weight: bold; color: #faf9ff; }
        table.kiku-matrix th, table.kiku-matrix td { border: 0; padding: 10px 8px; background: #22254a; }
        table.kiku-matrix thead th { background: #2c2f5c; color: #faf9ff; white-space: nowrap; min-width: 4.5em; }
        table.kiku-matrix tbody th { background: #2c2f5c; color: #faf9ff; text-align: left; font-weight: bold; min-width: 120px; }
        table.kiku-matrix th:first-child, table.kiku-matrix td:first-child { background: #2c2f5c; }
        table.kiku-matrix .kiku-comment { text-align: left; min-width: 150px; }
        table.kiku-matrix .kiku-empty { color: #c9c6ee; padding: 20px; }
        .kiku-matrix .kiku-sym { font-weight: bold; font-size: 1.2em; }
        .kiku-matrix .ans-ok  .kiku-sym { color: #faf9ff; }
        .kiku-matrix .ans-tri .kiku-sym { color: #a6a0f9; }
        .kiku-matrix .ans-ng  .kiku-sym { color: #c9c6ee; }
        .kiku-matrix .ans-none { background: #171931; box-shadow: inset 0 0 0 1px #5a5c86; }
        .kiku-matrix .ans-none .kiku-sym { color: #c9c6ee; font-size: 1em; }
        table.kiku-matrix tr.kiku-total th, table.kiku-matrix tr.kiku-total td { background: #33366a; font-weight: bold; }
        .kiku-matrix .kiku-zero { color: #c9c6ee; }

        /* 回答欄：候補日ごとに独立したラジオ群 */
        .kiku-ans { padding: 8px; }
        .kiku-ans-head, .kiku-ans-row { display: flex; gap: 2px; align-items: stretch; }
        .kiku-ans-head { font-size: 12px; color: #c9c6ee; padding: 0 0 4px; }
        .kiku-ans-head span, .kiku-ans-row .kiku-ans-date { flex: 0 0 10em; }
        .kiku-ans-head span + span { flex: 1 1 0; text-align: center; }
        fieldset.kiku-ans-row { border: 0; margin: 0 0 2px; padding: 0; min-width: 0; }
        .kiku-ans-row legend.kiku-ans-date { float: left; padding: 10px 8px; margin: 0 2px 0 0; box-sizing: border-box; width: 10em; background: #2c2f5c; font-weight: bold; font-variant-numeric: tabular-nums; word-break: break-all; }
        .kiku-ans-opts { display: flex; gap: 2px; flex: 1 1 auto; }
        label.kiku-opt { position: relative; display: flex; flex: 1 1 0; align-items: center; justify-content: center; gap: 4px; margin: 0; min-width: 5em; min-height: 44px; padding: 6px 4px; box-sizing: border-box; background: #22254a; color: #faf9ff; font-weight: normal; font-size: 14px; cursor: pointer; }
        label.kiku-opt:hover { background: #2f3263; }
        label.kiku-opt input { position: absolute; opacity: 0; width: 1px; height: 1px; margin: 0; }
        label.kiku-opt .kiku-opt-sym { font-weight: bold; font-size: 1.2em; }
        label.kiku-opt .kiku-mark { display: inline-block; width: 1em; text-align: center; visibility: hidden; font-weight: bold; }
        label.kiku-opt.is-checked { background: #ffdf79; color: #171931; font-weight: bold; }
        label.kiku-opt.is-checked .kiku-mark { visibility: visible; }
        /* フォーカスは選択とは別の輪郭で示す */
        label.kiku-opt:focus-within { outline: 3px solid #faf9ff; outline-offset: -3px; box-shadow: inset 0 0 0 5px #171931; }
        .kiku-summary { margin: 10px 2px 2px; font-size: 13px; color: #faf9ff; line-height: 1.6; }
        .kiku-summary strong { color: #ffdf79; }

        /* 狭幅：候補日を各行の見出しとして上に置き、回答3枠を横に並べる（各枠に回答名を表示） */
        @media (max-width: 560px) {
            body { padding: 10px; }
            .container { padding: 16px; }
            .kiku-ans-head { display: none; }
            .kiku-ans-row { flex-direction: column; }
            .kiku-ans-row legend.kiku-ans-date { float: none; width: 100%; margin: 0 0 2px; }
            .kiku-ans-row { margin-bottom: 8px; }
            label.kiku-opt { min-width: 0; padding: 6px 2px; gap: 2px; font-size: 13px; white-space: nowrap; }
        }
    </style>
</head>
<body>

<div class="container">
    <header class="app-header">
        <span class="logo-main">調整さん</span>
        <span class="logo-sub">庁内日程調整ツール</span>

        <!-- ログイン情報表示エリア -->
        <div class="login-info">
            Login: <strong><%= Server.HtmlEncode(UserDisplayName) %></strong>
        </div>
    </header>

    <!-- 新規作成画面 -->
    <div id="create-view">
        <h2>新規イベント作成</h2>
        <p style="font-size:14px; color:#666; margin-bottom:20px;">
            候補日程を入力してイベントページを作成します。<br>
            作成されたURLを参加者に共有してください。
        </p>

        <label>イベント名</label>
        <input type="text" id="new-title" placeholder="例：第3回DX推進会議">

        <label>主催者コメント（任意）</label>
        <textarea id="new-organizer-comment" rows="3" maxlength="1000" placeholder="例：師走の忙しい時期にすみません。ご都合のよい日程を回答してください。"></textarea>

        <label>候補日程（1行に1つ入力）</label>
        <textarea id="new-dates" rows="6" placeholder="5/20 10:00&#13;&#10;5/20 13:00&#13;&#10;5/21 10:00"></textarea>

        <button id="btn-create" class="btn-primary" onclick="execCreateEvent()">イベントを作成する</button>
    </div>

    <!-- 調整・閲覧画面 -->
    <div id="schedule-view" class="hidden">
        <h2 id="evt-title">イベント名</h2>
        <div id="organizer-comment" class="organizer-comment hidden">
            <div class="organizer-comment-title">主催者からのコメント</div>
            <div id="organizer-comment-body" class="organizer-comment-body"></div>
        </div>
        <div id="locked-banner" class="locked-banner hidden">このイベントは確定済みのため、回答を締め切っています</div>

        <div style="margin-bottom: 20px;">
            <span style="font-size:14px; font-weight:bold;">共有用URL：</span>
            <div id="share-url" class="share-url-box"></div>
            <button class="copy-btn" onclick="copyShareUrl()">URLをコピー</button>
        </div>

        <div id="table-container" class="kiku-panel"></div>

        <!-- 入力エリア -->
        <div id="input-container" class="input-area">
            <h3 style="margin-top:0;">出欠を入力する</h3>
            <label>氏名</label>
            <!-- AD取得した氏名を初期値に設定するための場所 -->
            <input type="text" id="my-name" placeholder="所属 氏名">

            <div id="date-inputs" class="kiku-panel kiku-ans"></div>

            <label>コメント（任意）</label>
            <input type="text" id="my-comment" placeholder="例：午後以降なら参加可能です">

            <button id="btn-submit" class="btn-primary" onclick="submitAnswer()">登録する</button>
        </div>

        <!-- 管理エリア -->
        <div class="admin-area hidden" id="admin-controls">
            <span style="font-size:0.9em; color:#666;">管理者メニュー：</span>
            <button class="btn-lock" onclick="execLockEvent()">確定して締め切る</button>
            <button class="btn-delete" onclick="execDeleteEvent()">削除する</button>
            <div id="inline-confirm" class="inline-confirm hidden">
                <p id="inline-confirm-msg"></p>
                <button id="btn-confirm-yes" class="btn-confirm-yes">はい</button>
                <button onclick="hideConfirm()" class="btn-confirm-cancel">キャンセル</button>
            </div>
        </div>

        <div style="margin-top:20px; text-align:right;">
            <a href="default.aspx" style="color:#007bff; text-decoration:none;">&laquo; トップに戻る</a>
        </div>
    </div>
</div>

<script>
    // サーバー側で取得した氏名をJS変数にセット (エスケープ処理付き)
    var currentUserDisplayName = "<%= System.Web.HttpUtility.JavaScriptStringEncode(UserDisplayName) %>";

    var currentEventId = "";
    var eventData = null;

    $(document).ready(function(){
        // 氏名欄にAD名を自動セット
        if(currentUserDisplayName) {
            $("#my-name").val(currentUserDisplayName);
        }

        // 回答の選択を変えたら、選択枠の表示と表外の控えを更新する（他の候補日の回答は変更しない）
        $("#date-inputs").on("change", "input[type=radio]", function(){
            syncAnswerMarks(this);
        });

        var params = new URLSearchParams(window.location.search);
        var id = params.get("id");
        if(id) {
            // 読み込み完了まで新規作成画面が一瞬見えてしまうため、先に隠す
            $("#create-view").addClass("hidden");
            loadEvent(id);
        }
    });

    // ---------------------------------------------------------
    // API呼び出し（成功判定と失敗時メッセージを一元化）
    // ---------------------------------------------------------
    function apiPost(mode, data, onSuccess){
        return $.post("default.aspx?mode=" + mode, data)
            .done(function(res){
                if(res && res.status === "ok"){
                    onSuccess(res);
                } else {
                    showToast("エラー：" + ((res && res.msg) ? res.msg : "処理に失敗しました"));
                }
            })
            .fail(function(){
                showToast("通信エラーが発生しました。時間をおいて再度お試しください。");
            });
    }

    function execCreateEvent(){
        var title = $.trim($("#new-title").val());
        var dates = $.trim($("#new-dates").val());

        if(!title || !dates) { showToast("イベント名と日程を入力してください"); return; }

        var $btn = $("#btn-create").prop("disabled", true);
        apiPost("create", { title: title, organizerComment: $("#new-organizer-comment").val(), dates: dates }, function(res){
            window.location.href = "default.aspx?id=" + encodeURIComponent(res.id);
        }).always(function(){ $btn.prop("disabled", false); });
    }

    function loadEvent(id){
        currentEventId = id;
        $.getJSON("default.aspx?mode=load&id=" + encodeURIComponent(id))
            .done(function(data){
                if(!data || data.status === "error"){
                    alert("イベントが見つかりません。削除された可能性があります。");
                    window.location.href = "default.aspx";
                    return;
                }

                eventData = data;
                $("#create-view").addClass("hidden");
                $("#schedule-view").removeClass("hidden");

                $("#evt-title").text(data.title);
                // 主催者コメント：テキストとして表示する（HTMLとして解釈させない）。
                // 空・空白のみ、または項目が無い既存イベントでは表示領域ごと隠す。
                var organizerComment = (typeof data.organizerComment === "string") ? $.trim(data.organizerComment) : "";
                if(organizerComment) {
                    $("#organizer-comment-body").text(organizerComment);
                    $("#organizer-comment").removeClass("hidden");
                } else {
                    $("#organizer-comment-body").text("");
                    $("#organizer-comment").addClass("hidden");
                }
                document.title = data.title + " - 調整さん";
                $("#share-url").text(window.location.href);
                renderTable(data);

                if(data.locked) {
                    $("#locked-banner").removeClass("hidden");
                    $("#input-container").addClass("hidden");
                } else {
                    $("#locked-banner").addClass("hidden");
                    $("#input-container").removeClass("hidden");
                    // 氏名欄が空のときだけAD名を補完する。
                    // (代理入力などで利用者が書き換えた氏名を登録後に戻さないため)
                    if(currentUserDisplayName && !$.trim($("#my-name").val())) {
                        $("#my-name").val(currentUserDisplayName);
                    }
                    renderInputs(data);
                }

                if(data.isOwner) {
                    $("#admin-controls").removeClass("hidden");
                    if(data.locked) {
                        $(".btn-lock").hide();
                    } else {
                        $(".btn-lock").show();
                    }
                } else {
                    $("#admin-controls").addClass("hidden");
                }
            })
            .fail(function(){
                $("#create-view").removeClass("hidden");
                showToast("イベントの読み込みに失敗しました。再読み込みしてください。");
            });
    }

    // 回答値（2/1/0）の記号と意味。値の定義はサーバー側のデータ構造に従う
    var ANSWER_DEFS = [
        { value: 2, sym: "○", text: "参加可",   cls: "ans-ok"  },
        { value: 1, sym: "△", text: "未定",     cls: "ans-tri" },
        { value: 0, sym: "×", text: "参加不可", cls: "ans-ng"  }
    ];
    function findAnswerDef(v){
        for(var k=0; k<ANSWER_DEFS.length; k++){ if(ANSWER_DEFS[k].value === v) return ANSWER_DEFS[k]; }
        return null;
    }

    function renderTable(data){
        var dates = data.dates || [];
        var participants = data.participants || [];

        var parts = [];
        parts.push('<table class="kiku-matrix"><caption>出欠一覧（回答者 <span class="kiku-num">' + participants.length + '</span> 人 × 候補日 <span class="kiku-num">' + dates.length + '</span> 件）</caption>');
        parts.push('<thead><tr><th scope="col" style="min-width:120px;">参加者</th>');
        dates.forEach(function(d){ parts.push('<th scope="col">' + escapeHtml(d) + '</th>'); });
        parts.push('<th scope="col" style="min-width:150px;">コメント</th></tr></thead><tbody>');

        if(participants.length === 0) {
            // 回答0件でも候補日を確認できるよう、表の枠は必ず表示する
            parts.push('<tr><td colspan="' + (dates.length + 2) + '" class="kiku-empty">まだ回答がありません。</td></tr>');
        } else {
            participants.forEach(function(p){
                var answers = p.answers || [];
                parts.push('<tr><th scope="row">' + escapeHtml(p.name) + '</th>');
                for(var i=0; i<dates.length; i++){
                    var def = findAnswerDef(answers[i]);
                    // 交点の名前（参加者、候補日：回答）。読み上げは行・列見出しで、マウスでは title で確認できる
                    var label = (def ? def.sym + " " + def.text : "未回答");
                    var title = escapeHtml(p.name + "、" + dates[i] + "：" + label);
                    if(def) {
                        parts.push('<td class="' + def.cls + '" title="' + title + '"><span class="kiku-sym" aria-hidden="true">' + def.sym + '</span><span class="sr-only">' + def.text + '</span></td>');
                    } else {
                        // 回答値が無いデータ（旧データ等）は「-」のまま、×とは別の枠で示す
                        parts.push('<td class="ans-none" title="' + title + '"><span class="kiku-sym" aria-hidden="true">-</span><span class="sr-only">未回答</span></td>');
                    }
                }
                parts.push('<td class="kiku-comment">' + escapeHtml(p.comment) + '</td></tr>');
            });

            parts.push('<tr class="kiku-total"><th scope="row">○の数</th>');
            for(var j=0; j<dates.length; j++){
                var count = 0;
                participants.forEach(function(p){ if(p.answers && p.answers[j]===2) count++; });
                parts.push('<td class="kiku-num' + (count === 0 ? ' kiku-zero' : '') + '" title="' + escapeHtml(dates[j] + "：○ " + count + "人") + '">' + count + '</td>');
            }
            // コメント列は集計の対象外
            parts.push('<td><span aria-hidden="true">-</span><span class="sr-only">対象外</span></td></tr>');
        }
        parts.push('</tbody></table>');
        $("#table-container").html(parts.join(''));
    }

    function renderInputs(data){
        var dates = data.dates || [];
        var participants = data.participants || [];
        // 入力中の氏名を優先して既存回答を復元する（AD名から書き換えた場合に対応）
        var myName = $.trim($("#my-name").val()) || currentUserDisplayName;
        var myAnswers = null;
        var myComment = null;
        participants.forEach(function(p){
            if(p.name && $.trim(p.name) === myName) { myAnswers = p.answers; myComment = p.comment || ""; }
        });

        var parts = [];
        // 列見出し（各枠にも回答名を表示しているため読み上げからは除く）
        parts.push('<div class="kiku-ans-head" aria-hidden="true"><span>候補日</span>');
        ANSWER_DEFS.forEach(function(def){ parts.push('<span>' + def.sym + ' ' + def.text + '</span>'); });
        parts.push('</div>');

        dates.forEach(function(d, idx){
            var val = (myAnswers && myAnswers[idx] !== undefined) ? myAnswers[idx] : 2;
            // 候補日ごとに独立したラジオ群（name="ans_{候補日番号}"）。値は従来どおり 2/1/0
            parts.push('<fieldset class="kiku-ans-row"><legend class="kiku-ans-date">' + escapeHtml(d) + '</legend><div class="kiku-ans-opts">');
            ANSWER_DEFS.forEach(function(def){
                var checked = (val === def.value);
                parts.push('<label class="kiku-opt' + (checked ? ' is-checked' : '') + '">'
                    + '<input type="radio" name="ans_' + idx + '" value="' + def.value + '"' + (checked ? ' checked' : '') + '>'
                    + '<span class="kiku-mark" aria-hidden="true">&#10003;</span>'
                    + '<span class="sr-only">' + escapeHtml(d) + '、</span>'
                    + '<span class="kiku-opt-sym" aria-hidden="true">' + def.sym + '</span>'
                    + '<span class="kiku-opt-txt">' + def.text + '</span></label>');
            });
            parts.push('</div></fieldset>');
        });
        // 表の外の控え（選択中の件数と、直前に選んだ交点）
        parts.push('<p id="ans-summary" class="kiku-summary"></p>');
        $("#date-inputs").html(parts.join(''));
        if (myComment !== null) $("#my-comment").val(myComment);
        updateAnswerSummary(null);
    }

    // 選択枠の表示（黄の反転とチェックマーク）を同じ候補日のラジオ群の中だけで付け替える
    function syncAnswerMarks(radio){
        $('#date-inputs input[name="' + radio.name + '"]').each(function(){
            $(this).closest("label.kiku-opt").toggleClass("is-checked", this.checked);
        });
        updateAnswerSummary(radio);
    }

    function updateAnswerSummary(changedRadio){
        var dates = (eventData && eventData.dates) || [];
        var counts = {};
        ANSWER_DEFS.forEach(function(def){ counts[def.value] = 0; });
        for(var i=0; i<dates.length; i++){
            var v = $('#date-inputs input[name="ans_'+i+'"]:checked').val();
            if(v !== undefined) counts[parseInt(v, 10)]++;
        }
        var html = '選択中：' + ANSWER_DEFS.map(function(def){
            return def.sym + ' ' + def.text + ' <span class="kiku-num">' + counts[def.value] + '</span>件';
        }).join('・');
        if(changedRadio && changedRadio.checked){
            var idx = parseInt(changedRadio.name.replace("ans_", ""), 10);
            var def = findAnswerDef(parseInt(changedRadio.value, 10));
            if(def && dates[idx] !== undefined){
                html += '<br>直前の変更：<strong>' + escapeHtml(dates[idx]) + '、' + def.sym + ' ' + def.text + '</strong>（登録するまで保存されません）';
            }
        }
        $("#ans-summary").html(html);
    }

    function submitAnswer(){
        var name = $.trim($("#my-name").val());
        if(!name){ showToast("名前を入力してください"); return; }

        var dates = (eventData && eventData.dates) || [];
        if(dates.length === 0){ showToast("候補日程がありません"); return; }

        var answers = [];
        for(var i=0; i<dates.length; i++){
            var val = $('input[name="ans_'+i+'"]:checked').val();
            if(val === undefined){ showToast("すべての候補日に回答してください"); return; }
            answers.push(val);
        }

        var $btn = $("#btn-submit").prop("disabled", true);
        apiPost("update", {
            id: currentEventId,
            name: name,
            answers: answers.join(","),
            comment: $("#my-comment").val()
        }, function(){
            loadEvent(currentEventId);
            showToast("登録しました。");
        }).always(function(){ $btn.prop("disabled", false); });
    }

    function execLockEvent() {
        showConfirm("本当に締め切りますか？締め切ると、これ以上回答を追加できなくなります。", function(){
            var $btns = $(".btn-lock, .btn-delete").prop("disabled", true);
            apiPost("lock", { id: currentEventId }, function(){
                loadEvent(currentEventId);
                showToast("締め切りました。");
            }).always(function(){ $btns.prop("disabled", false); });
        }, "#28a745");
    }

    function execDeleteEvent() {
        showConfirm("本当に削除しますか？この操作は取り消せません。", function(){
            var $btns = $(".btn-lock, .btn-delete").prop("disabled", true);
            apiPost("delete", { id: currentEventId }, function(){
                window.location.href = "default.aspx";
            }).always(function(){ $btns.prop("disabled", false); });
        }, "#dc3545");
    }

    // 一時的なテキストエリアを選択して document.execCommand("copy") でコピーする。
    // http接続（セキュアコンテキスト外）では navigator.clipboard が使えないための代替手段。
    // ボタン押下などの利用者操作の中で呼ぶ必要がある。成功したときだけ true を返す。
    function copyTextByExecCommand(text) {
        var ta = document.createElement("textarea");
        var active = document.activeElement;
        var ok = false;
        ta.value = text;
        ta.setAttribute("readonly", "");
        // 画面外に置く（display:none だと選択できない。16px はiOSの自動ズーム防止）
        ta.style.cssText = "position:fixed; top:0; left:-9999px; width:1px; height:1px; padding:0; border:0; opacity:0; font-size:16px;";
        document.body.appendChild(ta);
        try {
            ta.focus();
            ta.select();
            ta.setSelectionRange(0, text.length);
            ok = document.execCommand("copy");
        } catch(e) {
            ok = false;
        }
        document.body.removeChild(ta);
        if(active && active.focus) { try { active.focus(); } catch(e2) {} }
        return ok;
    }

    function copyShareUrl() {
        var url = $("#share-url").text();

        function onCopied() {
            var $btn = $(".copy-btn");
            $btn.text("コピーしました！").addClass("copied");
            setTimeout(function(){ $btn.text("URLをコピー").removeClass("copied"); }, 2000);
        }
        // 自動コピーできなかった場合は成功表示を出さず、手動でコピーできるようURLを表示する
        function onFailed() {
            window.prompt("自動でコピーできませんでした。URLを選択してコピー（Ctrl+C）してください。", url);
        }
        function tryExecCommand() {
            if(copyTextByExecCommand(url)) { onCopied(); } else { onFailed(); }
        }

        // https/localhost では Clipboard API を使う。http接続やフォーカス喪失時は
        // 使えない・失敗するため、execCommand → 手動コピー用の表示の順に試す
        if(navigator.clipboard && navigator.clipboard.writeText) {
            navigator.clipboard.writeText(url).then(onCopied, tryExecCommand);
        } else {
            tryExecCommand();
        }
    }

    var toastTimer = null;
    function showToast(msg) {
        var $t = $("#toast");
        $t.text(msg).addClass("show");
        // 連続表示時に前回のタイマーで消えてしまわないよう作り直す
        if(toastTimer) clearTimeout(toastTimer);
        toastTimer = setTimeout(function(){ $t.removeClass("show"); toastTimer = null; }, 2500);
    }

    function showConfirm(msg, action, btnColor) {
        $("#inline-confirm-msg").text(msg);
        $("#btn-confirm-yes").css("background", btnColor || "#dc3545")
            .off("click").on("click", function(){ hideConfirm(); action(); });
        $("#inline-confirm").removeClass("hidden");
    }

    function hideConfirm() {
        $("#inline-confirm").addClass("hidden");
    }

    function escapeHtml(str) {
        if(str === null || str === undefined) return "";
        return String(str).replace(/[&<>"']/g, function(m) {
            return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#039;' }[m];
        });
    }
</script>

<div id="toast" class="toast"></div>
</body>
</html>
