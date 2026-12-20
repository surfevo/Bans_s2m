/**
 * vim: set ts=4 sw=4 tw=99 noet:
 * =============================================================================
 * Bans_s2m
 * Copyright (C) 2026 Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl.
 * =============================================================================
 *
 * This program is free software; you can redistribute it and/or modify it under
 * the terms of the GNU General Public License, version 3.0, as published by the
 * Free Software Foundation.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
 * FOR A PARTICULAR PURPOSE.  See the GNU General Public License for more
 * details.
 *
 * You should have received a copy of the GNU General Public License along with
 * this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * As a special exception, Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl gives
 * you permission to link the code of this program (as well as its derivative
 * works) to "Counter-Strike 2," "Source 2," "Steam," and any Game MODs or
 * server software running on software by Valve Corporation. You must obey the
 * GNU General Public License in all respects for all other code used.
 *
 * Additionally, this exception applies to all derivative works unless
 * otherwise stated in LICENSE.txt.
 *
 * Authors:
 *   - Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl
 *
 * Project: Bans_s2m
 */

/*
 * Bans on Source2Mod, in SourcePawn: what SourceMod's basebans does, with the
 * bans in a database instead of banned_user.cfg.
 *
 *   ban <target> <time> [reason]       -> a player in game, by SteamID
 *   sm_banip <target|ip> <time> [reason]  -> by address
 *   addban <steamid> <time> [reason]   -> somebody who is not on the server
 *   unban <steamid|ip>                 -> lifts it (the row stays, marked)
 *   baninfo <steamid|ip>               -> the history of one SteamID or IP
 *
 * The bans live in the table s2m_bans of a connection from the core's
 * configs/databases.json (SQLite by default, MySQL to share them between
 * servers). The active ones are also kept in memory, so the check on connect
 * needs no query: a banned SteamID is turned away in ClientConnect, before
 * it takes a slot, and a banned address is kicked as soon as it shows (the
 * engine gives the address only once the client is connected). Once a player
 * is in, one query asks the database again -- for bans another server wrote
 * since the last refresh.
 */

#include <source2mod/api>
#undef REQUIRE_PLUGIN
#include <customhudmanager>
#define REQUIRE_PLUGIN

// Generated from plugin-metadata.json by tools/version_gen.py.
#include "version_gen"

#pragma semicolon 1
#pragma newdecls required

public Plugin myinfo =
{
	name = PLUGIN_DISPLAY_NAME,
	author = PLUGIN_AUTHOR,
	description = PLUGIN_DESCRIPTION,
	version = PLUGIN_FULL_VERSION,
	url = PLUGIN_URL
};

#define MAX_PLAYERS 64
#define MAX_NAME_LENGTH 128
#define CONSOLE_USERID -1

#define PERM_BAN       "admin.ban"
#define PERM_PERMANENT "admin.ban.permanent"
#define PERM_UNBAN     "admin.unban"

#define TABLE "s2m_bans"

/* ============================================================================
 *   Config (configs/bans/config.json)
 * ========================================================================== */

enum struct Settings
{
	char database[64];      // the connection of configs/databases.json
	int refreshSeconds;     // how often the active bans are read again
	bool activityEnabled;
	bool activityNames;
	bool hudEnabled;        // master toggle for CustomhudManager integration
	bool hudMenu;           // use Panorama HUD for !banmenu (false: CenterHtmlMenu)
	bool hudToasts;         // show ban/unban notifications via Panorama toasts
}

Settings g_Settings;

/* ============================================================================
 *   State
 * ========================================================================== */

ISource2ModSQLConnection g_Db;
bool g_DbReady;
char g_DbName[64];          // what g_Db was made from, to see a config change

// The active bans: SteamID64 / address -> expiry (unix time, 0 for good), and
// the reason. Read whole from the database at the start and every
// refreshSeconds, kept up to date by this server's own bans in between.
StringMap g_SteamBans;
StringMap g_SteamReasons;
StringMap g_IpBans;
StringMap g_IpReasons;

Source2ModTimer g_RefreshTimer;
bool g_RefreshTimerRunning;

bool g_HudLoaded;
CustomHudMenu g_BanHudMenu[MAX_PLAYERS];
int g_BanMenuTarget[MAX_PLAYERS];
int g_BanMenuMinutes[MAX_PLAYERS];

int g_BanDurations[] = { 10, 30, 60, 1440, 10080, 0 };
char g_BanDurationLabels[6][] = { "10m", "30m", "1h", "1d", "1w", "Permanent" };
char g_BanReasons[6][] = { "Cheating", "Griefing", "Toxic / Abuse", "Spam", "Exploiting", "Rule Violation" };

public void OnPluginStart()
{
	Source2ModTranslations.LoadPhraseFile("common.phrases");
	Source2ModTranslations.LoadPhraseFile("bans.phrases");

	g_SteamBans = new StringMap();
	g_SteamReasons = new StringMap();
	g_IpBans = new StringMap();
	g_IpReasons = new StringMap();

	RegisterConfig();

	RegisterBanCommand("ban", Cmd_Ban, PERM_BAN);
	RegisterBanCommand("banip", Cmd_BanIp, PERM_BAN);
	RegisterBanCommand("addban", Cmd_AddBan, PERM_BAN);
	RegisterBanCommand("unban", Cmd_Unban, PERM_UNBAN);
	RegisterBanCommand("baninfo", Cmd_BanInfo, PERM_BAN);
	RegisterBanCommand("banmenu", Cmd_BanMenu, PERM_BAN);

	Source2ModHooks.Hook(HookPoint_ClientConnect, OnClientConnect, false);
	Source2ModHooks.Hook(HookPoint_ClientConnected, OnClientConnected, true);
	Source2ModHooks.Hook(HookPoint_ClientPutInServer, OnClientPutInServer, true);

	g_HudLoaded = Source2ModNatives.LibraryExists("CustomHud");
	Source2ModApi.Log("[Bans] Loaded (CustomHud library=%s, hud=%s, menu=%s)", g_HudLoaded ? "present" : "absent", g_Settings.hudEnabled ? "enabled" : "disabled", g_Settings.hudMenu ? "panorama" : "html");
}

public void OnPluginEnd()
{
	for (int i = 0; i < MAX_PLAYERS; i++)
		CloseBanHudMenu(i);
}

public void OnLibraryAdded(const char[] name)
{
	if (Source2ModUtils.Equal(name, "CustomHud"))
	{
		g_HudLoaded = true;
		Source2ModApi.Log("[Bans] CustomHud library detected; Panorama ban menu/toasts active");
	}
}

public void OnLibraryRemoved(const char[] name)
{
	if (Source2ModUtils.Equal(name, "CustomHud"))
	{
		g_HudLoaded = false;
		for (int i = 0; i < MAX_PLAYERS; i++)
			g_BanHudMenu[i] = null;
		Source2ModApi.Log("[Bans] CustomHud library removed; falling back to CenterHtmlMenu");
	}
}

bool HasHud()
{
	return g_Settings.hudEnabled && g_HudLoaded && CustomHud.IsAvailable();
}

void CloseBanHudMenu(int slot)
{
	if (slot >= 0 && slot < MAX_PLAYERS && g_BanHudMenu[slot] != null)
	{
		delete g_BanHudMenu[slot];
		g_BanHudMenu[slot] = null;
	}
}

// The bare name, as Source2Mod plugins name their commands ("kick", "!kick").
// A name the engine (or another plugin) already has is registered as
// sm_<name> instead: on the console that full name, in chat "!<name>" all the
// same -- the core takes a chat command without its sm_ prefix (an older core
// needs "!sm_<name>"). Registering the taken bare name would listen on the
// engine's own command (its "exec" of every cfg, "+map" at the start). A
// name of ours from before a hot reload is ours, not taken.
void RegisterBanCommand(const char[] name, Source2ModChatHandler handler, const char[] permission)
{
	if (Source2ModCommands.Exists(name, true) && !IsOwnCommand(name))
	{
		char prefixed[64];
		Source2ModApi.Format(prefixed, sizeof(prefixed), "sm_%s", name);
		Source2ModCommands.RegisterConCommand(prefixed, handler, permission);
	}
	else
		Source2ModCommands.RegisterConCommand(name, handler, permission);
}

// Ours from before a hot reload: the core keeps the ConCommand and hands it
// back; its help text says so ("Registered command: <name>").
bool IsOwnCommand(const char[] name)
{
	char help[128], expected[128];
	int flags[2];
	if (!Source2ModCommands.GetInfo(name, help, sizeof(help), flags))
		return false;
	Source2ModApi.Format(expected, sizeof(expected), "Registered command: %s", name);
	return Source2ModUtils.Equal(help, expected);
}

void RegisterConfig()
{
	Source2ModConfigDefaults defaults = new Source2ModConfigDefaults();
	defaults.AddString("Database", "default", "The connection of configs/databases.json the bans are kept in (MySQL to share them between servers)");
	defaults.AddInt("RefreshSeconds", 60, "How often the active bans are read from the database again (bans of other servers sharing it)");
	defaults.AddBool("/Activity/Enabled", true, "Tell everybody in chat who was banned");
	defaults.AddBool("/Activity/ShowNames", true, "Name the admin in it (false: \"ADMIN\")");
	defaults.AddBool("/Hud/Enabled", true, "Enable optional CustomhudManager integration");
	defaults.AddBool("/Hud/Menu", true, "Use Panorama HUD for !banmenu (false: CenterHtmlMenu)");
	defaults.AddBool("/Hud/Toasts", true, "Show ban and unban notifications as Panorama toast cards");

	// The handle lives as long as the plugin; OnConfig gets it on every reload.
	defaults.Register("config", OnConfig);
	delete defaults;
}

public void OnConfig(Source2ModConfig config, ConfigChange reason)
{
	ISource2ModJSONValue value = config.Find("/Database");
	if (value != null)
		value.AsString(g_Settings.database, sizeof(g_Settings.database), "default");
	else
		Source2ModUtils.Copy(g_Settings.database, sizeof(g_Settings.database), "default");

	g_Settings.refreshSeconds = Clamp(CfgInt(config, "/RefreshSeconds", 60), 10, 3600);
	g_Settings.activityEnabled = CfgBool(config, "/Activity/Enabled", true);
	g_Settings.activityNames = CfgBool(config, "/Activity/ShowNames", true);
	g_Settings.hudEnabled = CfgBool(config, "/Hud/Enabled", true);
	g_Settings.hudMenu = CfgBool(config, "/Hud/Menu", true);
	g_Settings.hudToasts = CfgBool(config, "/Hud/Toasts", true);

	// Another database: connect to it. The same one: only the timer changes.
	if (g_Db == null || !Source2ModUtils.Equal(g_DbName, g_Settings.database))
		ConnectDatabase();
	StartRefreshTimer();
}

int CfgInt(Source2ModConfig config, const char[] pointer, int def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsInt(def) : def;
}

bool CfgBool(Source2ModConfig config, const char[] pointer, bool def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsBool(def) : def;
}

int Clamp(int value, int lo, int hi)
{
	return value < lo ? lo : (value > hi ? hi : value);
}

/* ============================================================================
 *   The database
 * ========================================================================== */

void ConnectDatabase()
{
	g_DbReady = false;
	if (g_Db != null)
		delete g_Db;

	Source2ModUtils.Copy(g_DbName, sizeof(g_DbName), g_Settings.database);
	g_Db = Source2ModSQL.CreateNamedConnection(g_DbName);
	if (g_Db == null)
	{
		Source2ModApi.LogError("No connection \"%s\" in configs/databases.json: no bans are kept or checked", g_DbName);
		return;
	}
	g_Db.Connect(OnDbConnected);
}

public void OnDbConnected(bool success, any data)
{
	if (!success)
	{
		Source2ModApi.LogError("Could not connect to the database \"%s\": no bans are kept or checked", g_DbName);
		return;
	}

	// One table for both drivers; only the auto-increment and the indexes differ.
	if (g_Db.GetDriver() == SQLDriver_MySQL)
	{
		g_Db.Query("CREATE TABLE IF NOT EXISTS " ... TABLE ... " ("
			... "id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, "
			... "steamid VARCHAR(32) NOT NULL DEFAULT '', "
			... "ip VARCHAR(64) NOT NULL DEFAULT '', "
			... "name VARCHAR(128) NOT NULL DEFAULT '', "
			... "reason VARCHAR(255) NOT NULL DEFAULT '', "
			... "admin_steamid VARCHAR(32) NOT NULL DEFAULT '', "
			... "admin_name VARCHAR(128) NOT NULL DEFAULT '', "
			... "created INT NOT NULL DEFAULT 0, "
			... "expires INT NOT NULL DEFAULT 0, "
			... "removed INT NOT NULL DEFAULT 0, "
			... "removed_by VARCHAR(128) NOT NULL DEFAULT '', "
			... "INDEX (steamid), INDEX (ip)) DEFAULT CHARSET=utf8mb4", OnTableReady);
	}
	else
	{
		g_Db.Query("CREATE TABLE IF NOT EXISTS " ... TABLE ... " ("
			... "id INTEGER PRIMARY KEY AUTOINCREMENT, "
			... "steamid TEXT NOT NULL DEFAULT '', "
			... "ip TEXT NOT NULL DEFAULT '', "
			... "name TEXT NOT NULL DEFAULT '', "
			... "reason TEXT NOT NULL DEFAULT '', "
			... "admin_steamid TEXT NOT NULL DEFAULT '', "
			... "admin_name TEXT NOT NULL DEFAULT '', "
			... "created INTEGER NOT NULL DEFAULT 0, "
			... "expires INTEGER NOT NULL DEFAULT 0, "
			... "removed INTEGER NOT NULL DEFAULT 0, "
			... "removed_by TEXT NOT NULL DEFAULT '')", OnSqliteTable);
	}
}

public void OnSqliteTable(ISource2ModSQLQuery query, any data)
{
	if (query == null)
	{
		Source2ModApi.LogError("Could not create the table " ... TABLE);
		return;
	}
	g_Db.Query("CREATE INDEX IF NOT EXISTS " ... TABLE ... "_steamid ON " ... TABLE ... " (steamid)", OnIgnoreResult);
	g_Db.Query("CREATE INDEX IF NOT EXISTS " ... TABLE ... "_ip ON " ... TABLE ... " (ip)", OnTableReady);
}

public void OnIgnoreResult(ISource2ModSQLQuery query, any data)
{
	if (query == null)
		Source2ModApi.LogError("A query on " ... TABLE ... " failed");
}

public void OnTableReady(ISource2ModSQLQuery query, any data)
{
	if (query == null)
	{
		Source2ModApi.LogError("Could not create the table " ... TABLE);
		return;
	}
	g_DbReady = true;
	LoadBans();
}

void StartRefreshTimer()
{
	if (g_RefreshTimerRunning)
		Source2ModScheduler.KillTimer(g_RefreshTimer);
	g_RefreshTimer = Source2ModScheduler.AddTimer(float(g_Settings.refreshSeconds), Timer_Refresh, 0, TIMER_FLAG_REPEAT);
	g_RefreshTimerRunning = true;
}

public void Timer_Refresh(any data)
{
	LoadBans();
}

public void Source2Mod_OnLevelInit(const char[] mapName, const char[] mapEntities, const char[] oldLevel, const char[] landmarkName, bool loadGame, bool background)
{
	LoadBans();
}

// Every active ban, into fresh maps that replace the old ones when complete:
// a ban lifted on another server goes with the next refresh.
void LoadBans()
{
	if (!g_DbReady)
		return;
	char query[256];
	Source2ModApi.Format(query, sizeof(query),
		"SELECT steamid, ip, expires, reason FROM " ... TABLE ... " WHERE removed = 0 AND (expires = 0 OR expires > %d)",
		Source2ModUtils.GetTime());
	g_Db.Query(query, OnBansLoaded);
}

public void OnBansLoaded(ISource2ModSQLQuery query, any data)
{
	if (query == null)
	{
		Source2ModApi.LogError("Could not read the bans; the ones in memory stay");
		return;
	}

	StringMap steamBans = new StringMap(), steamReasons = new StringMap();
	StringMap ipBans = new StringMap(), ipReasons = new StringMap();

	ISource2ModSQLResult rows = query.GetResultSet();
	char steamId[32], ip[64], reason[256];
	while (rows != null && rows.FetchRow())
	{
		rows.GetString(0, steamId, sizeof(steamId));
		rows.GetString(1, ip, sizeof(ip));
		int expires = rows.GetInt(2);
		rows.GetString(3, reason, sizeof(reason));
		if (steamId[0] != '\0')
			AddToCache(steamBans, steamReasons, steamId, expires, reason);
		if (ip[0] != '\0')
			AddToCache(ipBans, ipReasons, ip, expires, reason);
	}

	delete g_SteamBans; delete g_SteamReasons; delete g_IpBans; delete g_IpReasons;
	g_SteamBans = steamBans; g_SteamReasons = steamReasons;
	g_IpBans = ipBans; g_IpReasons = ipReasons;
}

// Two bans of one key: the one that lasts longer counts.
void AddToCache(StringMap bans, StringMap reasons, const char[] key, int expires, const char[] reason)
{
	int known;
	if (bans.GetValue(key, known) && (known == 0 || (expires != 0 && expires <= known)))
		return;
	bans.SetValue(key, expires);
	reasons.SetString(key, reason);
}

/**
 * Whether `key` is banned now; its expiry (0 for good) and reason.
 */
bool FindBan(StringMap bans, StringMap reasons, const char[] key, int &expires, char[] reason, int maxlen)
{
	if (key[0] == '\0' || !bans.GetValue(key, expires))
		return false;
	if (expires != 0 && expires <= Source2ModUtils.GetTime())
	{
		bans.Remove(key);
		reasons.Remove(key);
		return false;
	}
	if (!reasons.GetString(key, reason, maxlen))
		reason[0] = '\0';
	return true;
}

/* ============================================================================
 *   On connect
 * ========================================================================== */

// The SteamID the client claims, before Steam has confirmed it: turned away
// before it takes a slot. A confirmed SteamID that differs is caught by the
// query in ClientPutInServer.
public Source2ModAction OnClientConnect(ClientConnectContext ctx, bool post, bool &result)
{
	char steamId[32], reason[256];
	ctx.GetXuid(steamId, sizeof(steamId));
	int expires;
	if (!FindBan(g_SteamBans, g_SteamReasons, steamId, expires, reason, sizeof(reason)))
		return Action_Ignore;

	char text[512], name[MAX_NAME_LENGTH];
	BanMessage(SOURCE2MOD_LANG_SERVER, expires, reason, text, sizeof(text));
	ctx.SetRejectReason(text);
	ctx.GetName(name, sizeof(name));
	Source2ModApi.Log("Refused %s (%s): banned", name, steamId);
	result = false;
	return Action_Supersede;
}

// The address: the engine has it only now, so a banned one is kicked on the
// next frame rather than refused.
public Source2ModAction OnClientConnected(ClientConnectedContext ctx, bool post)
{
	if (ctx.fakePlayer)
		return Action_Ignore;

	char address[64], reason[256];
	ctx.GetAddress(address, sizeof(address));
	StripPort(address);
	int expires;
	if (FindBan(g_IpBans, g_IpReasons, address, expires, reason, sizeof(reason)))
	{
		DataPack pack = new DataPack();
		pack.WriteCell(ctx.slot.Get());
		pack.WriteString(address);
		Source2ModScheduler.NextFrame(Task_KickBannedAddress, pack);
	}
	return Action_Ignore;
}

public void Task_KickBannedAddress(any data)
{
	DataPack pack = view_as<DataPack>(data);
	pack.Reset();
	int slot = pack.ReadCell();
	char address[64], now[64], reason[256];
	pack.ReadString(address, sizeof(address));
	delete pack;

	// Still the same client: the slot may have changed hands in a frame.
	CServerSideClient client = CServerSideClient(CPlayerSlot(slot));
	if (!client.IsValid)
		return;
	client.GetIpAddress(now, sizeof(now));
	int expires;
	if (!Source2ModUtils.Equal(now, address) || !FindBan(g_IpBans, g_IpReasons, address, expires, reason, sizeof(reason)))
		return;

	KickBanned(slot, expires, reason);
	Source2ModApi.Log("Kicked %s: banned address", address);
}

// In game: the database is asked once more, for a ban the memory does not
// have yet -- written by another server since the last refresh, or on the
// SteamID Steam confirmed rather than the one the client claimed.
public Source2ModAction OnClientPutInServer(ClientPutInServerContext ctx, bool post)
{
	if (ctx.type != 0 || !g_DbReady)
		return Action_Ignore;

	char steamId[32], ip[64], steamEsc[64], ipEsc[128], query[512];
	ctx.GetXuid(steamId, sizeof(steamId));
	CServerSideClient(ctx.slot).GetIpAddress(ip, sizeof(ip));
	g_Db.Escape(steamId, steamEsc, sizeof(steamEsc));
	g_Db.Escape(ip, ipEsc, sizeof(ipEsc));

	Source2ModApi.Format(query, sizeof(query),
		"SELECT steamid, ip, expires, reason FROM " ... TABLE ... " WHERE removed = 0 AND (expires = 0 OR expires > %d) AND (steamid = '%s' OR (ip <> '' AND ip = '%s')) ORDER BY expires = 0 DESC, expires DESC LIMIT 1",
		Source2ModUtils.GetTime(), steamEsc, ipEsc);
	g_Db.Query(query, OnPutInServerChecked, Source2ModClients.GetUserId(ctx.slot));
	return Action_Ignore;
}

public void OnPutInServerChecked(ISource2ModSQLQuery query, any userId)
{
	if (query == null)
		return;
	ISource2ModSQLResult rows = query.GetResultSet();
	if (rows == null || !rows.FetchRow())
		return;

	char steamId[32], ip[64], reason[256];
	rows.GetString(0, steamId, sizeof(steamId));
	rows.GetString(1, ip, sizeof(ip));
	int expires = rows.GetInt(2);
	rows.GetString(3, reason, sizeof(reason));
	if (steamId[0] != '\0')
		AddToCache(g_SteamBans, g_SteamReasons, steamId, expires, reason);
	if (ip[0] != '\0')
		AddToCache(g_IpBans, g_IpReasons, ip, expires, reason);

	CPlayerSlot slot = Source2ModClients.FromUserId(userId);
	if (slot.Get() < 0)
		return;
	KickBanned(slot.Get(), expires, reason);
	Source2ModApi.Log("Kicked user id %d: banned (%s)", userId, steamId[0] != '\0' ? steamId : ip);
}

void StripPort(char[] address)
{
	int colon = Source2ModUtils.Find(address, ":");
	if (colon != -1)
		address[colon] = '\0';
}

// What a banned player reads: why, and for how long.
void BanMessage(CPlayerSlot target, int expires, const char[] reason, char[] buffer, int maxlen)
{
	char left[64];
	if (expires == 0)
		Source2ModTranslations.FormatPhrase(left, sizeof(left), target, "Permanently");
	else
		FormatDuration((expires - Source2ModUtils.GetTime() + 59) / 60, left, sizeof(left));

	if (reason[0] != '\0')
		Source2ModTranslations.FormatPhrase(buffer, maxlen, target, "Banned Reason", left, reason);
	else
		Source2ModTranslations.FormatPhrase(buffer, maxlen, target, "Banned No Reason", left);
}

// CS2 shows a kicked player its own text: ours goes to their console first.
void KickBanned(int slot, int expires, const char[] reason)
{
	char text[512];
	BanMessage(CPlayerSlot(slot), expires, reason, text, sizeof(text));
	CServerSideClient client = CServerSideClient(CPlayerSlot(slot));
	if (!client.IsValid)
		return;
	if (!client.IsFakePlayer)
		client.PrintToConsole(text);
	client.Disconnect(NETWORK_DISCONNECT_KICKBANADDED, text);
}

/* ============================================================================
 *   Times
 * ========================================================================== */

/**
 * "30", "30m", "2h", "1d", "1w" (minutes, hours, days, weeks); 0 for good.
 * @return The minutes, -1 for anything else
 */
int ParseMinutes(const char[] text)
{
	int len = Source2ModUtils.Length(text);
	if (len == 0)
		return -1;
	int unit = 1;
	int digits = len;
	switch (CharToLower(text[len - 1]))
	{
		case 'm': { unit = 1; digits--; }
		case 'h': { unit = 60; digits--; }
		case 'd': { unit = 60 * 24; digits--; }
		case 'w': { unit = 60 * 24 * 7; digits--; }
	}
	if (digits == 0 || digits > 7)
		return -1;
	int value = 0;
	for (int i = 0; i < digits; i++)
	{
		if (text[i] < '0' || text[i] > '9')
			return -1;
		value = value * 10 + (text[i] - '0');
	}
	return value * unit;
}

int CharToLower(int c)
{
	return (c >= 'A' && c <= 'Z') ? c + ('a' - 'A') : c;
}

// "1w 2d 3h 4m", without the parts that are 0; at least "1m".
void FormatDuration(int minutes, char[] buffer, int maxlen)
{
	if (minutes < 1)
		minutes = 1;
	int weeks = minutes / (60 * 24 * 7);
	minutes %= 60 * 24 * 7;
	int days = minutes / (60 * 24);
	minutes %= 60 * 24;
	int hours = minutes / 60;
	minutes %= 60;

	buffer[0] = '\0';
	if (weeks > 0) Source2ModApi.Format(buffer, maxlen, "%s%dw ", buffer, weeks);
	if (days > 0) Source2ModApi.Format(buffer, maxlen, "%s%dd ", buffer, days);
	if (hours > 0) Source2ModApi.Format(buffer, maxlen, "%s%dh ", buffer, hours);
	if (minutes > 0) Source2ModApi.Format(buffer, maxlen, "%s%dm ", buffer, minutes);
	int len = Source2ModUtils.Length(buffer);
	if (len > 0)
		buffer[len - 1] = '\0';
}

/* ============================================================================
 *   Chat and console
 * ========================================================================== */

bool IsPlayer(int slot)
{
	return slot >= 0 && slot < MAX_PLAYERS && CCSPlayerController.FromSlot(CPlayerSlot(slot)) != NULL_ENTITY;
}

// One line in a player's chat, behind the plugin's prefix (the "Prefix"
// phrase, in green). The leading space keeps the client from dropping the
// first colour code.
void ChatTo(int slot, const char[] text)
{
	CCSPlayerController player = CCSPlayerController.FromSlot(CPlayerSlot(slot));
	if (player == NULL_ENTITY || player.IsBot())
		return;
	char prefix[64], line[640];
	Source2ModTranslations.Translate("Prefix", CPlayerSlot(slot), prefix, sizeof(prefix));
	Source2ModApi.Format(line, sizeof(line), " %s%s%s %s", CHAT_GREEN, prefix, CHAT_DEFAULT, text);
	player.PrintToChat(line);
}

void Reply(Source2ModCommandContext ctx, const char[] format, any ...)
{
	char text[512];
	CPlayerSlot slot = ctx.GetPlayerSlot();
	Source2ModTranslations.SetFormatTarget(slot);
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);

	if (!IsPlayer(slot.Get()))
		Source2ModCommands.ReplyToCommand(ctx, "%s", text);
	else
		ChatTo(slot.Get(), text);
}

// Who asked, for an answer that comes after the query: the player by user id,
// or the server console (CONSOLE_USERID).
int CallerId(Source2ModCommandContext ctx)
{
	int slot = ctx.GetPlayerSlot().Get();
	return IsPlayer(slot) ? Source2ModClients.GetUserId(CPlayerSlot(slot)) : CONSOLE_USERID;
}

void ReplyLater(int callerId, const char[] format, any ...)
{
	char text[512];
	if (callerId == CONSOLE_USERID)
	{
		Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);
		Source2ModApi.Format(text, sizeof(text), format, ...);
		Source2ModApi.ConPrintf("%s\n", text);
		return;
	}
	CPlayerSlot slot = Source2ModClients.FromUserId(callerId);
	if (slot.Get() < 0 || !IsPlayer(slot.Get()))
		return;
	Source2ModTranslations.SetFormatTarget(slot);
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);
	ChatTo(slot.Get(), text);
}

// A line of the history: the server console, or the player's own console.
void ConsoleLater(int callerId, const char[] text)
{
	if (callerId == CONSOLE_USERID)
	{
		Source2ModApi.ConPrintf("%s\n", text);
		return;
	}
	CPlayerSlot slot = Source2ModClients.FromUserId(callerId);
	if (slot.Get() >= 0 && IsPlayer(slot.Get()))
		CCSPlayerController.FromSlot(slot).PrintToConsole(text);
}

void GetCallerName(int slot, char[] buffer, int maxlen)
{
	if (IsPlayer(slot))
		CCSPlayerController.FromSlot(CPlayerSlot(slot)).GetPlayerName(buffer, maxlen);
	else
		Source2ModUtils.Copy(buffer, maxlen, "Console");
}

void GetCallerSteamId(int slot, char[] buffer, int maxlen)
{
	if (IsPlayer(slot))
		Source2ModPermissions.GetPlayerSteamID(CPlayerSlot(slot), buffer, maxlen);
	else
		Source2ModUtils.Copy(buffer, maxlen, "console");
}

/**
 * A ban, in everybody's chat (each in their language) and in the log:
 * {1} the admin, {2} who, {3} for how long, {4} the reason.
 */
void ShowBan(int admin, const char[] target, int minutes, const char[] reason)
{
	char adminName[MAX_NAME_LENGTH], shownAdmin[MAX_NAME_LENGTH], duration[64], text[512];
	GetCallerName(admin, adminName, sizeof(adminName));

	if (g_Settings.activityEnabled)
	{
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		{
			if (!IsPlayer(i))
				continue;
			if (g_Settings.activityNames || i == admin)
				Source2ModUtils.Copy(shownAdmin, sizeof(shownAdmin), adminName);
			else
				Source2ModTranslations.Translate("Anonymous Admin", CPlayerSlot(i), shownAdmin, sizeof(shownAdmin));
			DurationText(CPlayerSlot(i), minutes, duration, sizeof(duration));
			Source2ModTranslations.FormatPhrase(text, sizeof(text), CPlayerSlot(i), reason[0] != '\0' ? "Activity Banned Reason" : "Activity Banned",
				shownAdmin, target, duration, reason);
			ChatTo(i, text);
			if (HasHud() && g_Settings.hudToasts)
			{
				CCSPlayerController targetCtrl = CCSPlayerController.FromSlot(CPlayerSlot(i));
				if (targetCtrl != NULL_ENTITY && !targetCtrl.IsBot())
					CustomHud.ShowToast(CPlayerSlot(i), HudToast_Danger, "PLAYER BANNED", text, 5.0);
			}
		}
	}

	char steamId[32];
	GetCallerSteamId(admin, steamId, sizeof(steamId));
	DurationText(SOURCE2MOD_LANG_SERVER, minutes, duration, sizeof(duration));
	Source2ModApi.Log("(%s) %s banned %s %s: %s", steamId, adminName, target, duration, reason[0] != '\0' ? reason : "-");
}

// "permanently" or "for 2d 3h", in the reader's language.
void DurationText(CPlayerSlot reader, int minutes, char[] buffer, int maxlen)
{
	if (minutes == 0)
	{
		Source2ModTranslations.FormatPhrase(buffer, maxlen, reader, "Permanently");
		return;
	}
	char span[48];
	FormatDuration(minutes, span, sizeof(span));
	Source2ModTranslations.FormatPhrase(buffer, maxlen, reader, "For Duration", span);
}

/*
 * The arguments, split here rather than by the engine: its tokenizer breaks
 * at ':' as well, so "STEAM_1:0:12345" or "[U:1:24690]" would arrive as five
 * arguments. ArgS() is the line after the command as it was typed; it is
 * split on spaces, a "quoted" part kept whole. Argument 1 is the first one.
 */

// Where argument `index` starts in `line` and how long it is; false when
// there are fewer.
bool FindArg(const char[] line, int index, int &start, int &length)
{
	int pos = 0, current = 0;
	while (line[pos] != '\0')
	{
		while (line[pos] == ' ' || line[pos] == '\t')
			pos++;
		if (line[pos] == '\0')
			break;

		current++;
		bool quoted = line[pos] == '"';
		int begin = quoted ? pos + 1 : pos;
		int end = begin;
		while (line[end] != '\0' && (quoted ? line[end] != '"' : (line[end] != ' ' && line[end] != '\t')))
			end++;

		if (current == index)
		{
			start = begin;
			length = end - begin;
			return true;
		}
		pos = (quoted && line[end] == '"') ? end + 1 : end;
	}
	return false;
}

int CountArgs(Source2ModCommandArgs args)
{
	char line[512];
	args.ArgS(line, sizeof(line));
	int count = 0, start, length;
	while (FindArg(line, count + 1, start, length))
		count++;
	return count;
}

void GetArg(Source2ModCommandArgs args, int index, char[] buffer, int maxlen)
{
	char line[512];
	args.ArgS(line, sizeof(line));
	int start, length;
	buffer[0] = '\0';
	if (!FindArg(line, index, start, length))
		return;
	int n = length < maxlen - 1 ? length : maxlen - 1;
	for (int i = 0; i < n; i++)
		buffer[i] = line[start + i];
	buffer[n] = '\0';
}

// Everything from argument `from` on, as typed (a reason with its colons).
void JoinArgs(Source2ModCommandArgs args, int from, char[] buffer, int maxlen)
{
	char line[512];
	args.ArgS(line, sizeof(line));
	int start, length;
	buffer[0] = '\0';
	if (!FindArg(line, from, start, length))
		return;
	Source2ModUtils.Copy(buffer, maxlen, line[start]);
	// A reason typed in quotes as one argument loses the closing one too (the
	// opening one is before `start`).
	int len = Source2ModUtils.Length(buffer);
	if (start > 0 && line[start - 1] == '"' && len > 0 && buffer[len - 1] == '"')
		buffer[len - 1] = '\0';
}

/* ============================================================================
 *   Banning
 * ========================================================================== */

/**
 * The time argument, or the reason the caller cannot use it in their reply.
 * A permanent ban takes admin.ban.permanent (the console may).
 * @return The minutes, -1 on an error
 */
int ReadTime(Source2ModCommandContext ctx, const char[] text)
{
	int minutes = ParseMinutes(text);
	if (minutes < 0)
	{
		Reply(ctx, "%t", "Bad Time", text);
		return -1;
	}
	int slot = ctx.GetPlayerSlot().Get();
	if (minutes == 0 && IsPlayer(slot) && !Source2ModPermissions.PlayerHasPermission(CPlayerSlot(slot), PERM_PERMANENT))
	{
		Reply(ctx, "%t", "No Permanent");
		return -1;
	}
	return minutes;
}

bool DbReady(Source2ModCommandContext ctx)
{
	if (!g_DbReady)
		Reply(ctx, "%t", "Database Not Ready");
	return g_DbReady;
}

/**
 * One row, in memory at once and in the database after: the check on connect
 * already knows it, the query is only for the record.
 */
void StoreBan(int admin, const char[] steamId, const char[] ip, const char[] name, int minutes, const char[] reason)
{
	int now = Source2ModUtils.GetTime();
	int expires = minutes == 0 ? 0 : now + minutes * 60;
	if (steamId[0] != '\0')
		AddToCache(g_SteamBans, g_SteamReasons, steamId, expires, reason);
	if (ip[0] != '\0')
		AddToCache(g_IpBans, g_IpReasons, ip, expires, reason);

	char adminName[MAX_NAME_LENGTH], adminSteamId[32];
	GetCallerName(admin, adminName, sizeof(adminName));
	GetCallerSteamId(admin, adminSteamId, sizeof(adminSteamId));

	char eSteam[64], eIp[128], eName[2 * MAX_NAME_LENGTH + 1], eReason[512], eAdminSteam[64], eAdminName[2 * MAX_NAME_LENGTH + 1];
	g_Db.Escape(steamId, eSteam, sizeof(eSteam));
	g_Db.Escape(ip, eIp, sizeof(eIp));
	g_Db.Escape(name, eName, sizeof(eName));
	g_Db.Escape(reason, eReason, sizeof(eReason));
	g_Db.Escape(adminSteamId, eAdminSteam, sizeof(eAdminSteam));
	g_Db.Escape(adminName, eAdminName, sizeof(eAdminName));

	char query[2048];
	Source2ModApi.Format(query, sizeof(query),
		"INSERT INTO " ... TABLE ... " (steamid, ip, name, reason, admin_steamid, admin_name, created, expires) VALUES ('%s', '%s', '%s', '%s', '%s', '%s', %d, %d)",
		eSteam, eIp, eName, eReason, eAdminSteam, eAdminName, now, expires);
	g_Db.Query(query, OnBanStored);
}

public void OnBanStored(ISource2ModSQLQuery query, any data)
{
	if (query == null)
		Source2ModApi.LogError("Could not write a ban to the database; it holds until the next refresh only");
}

// The reason: everything after the time, cut to what the column takes.
void ReadReason(Source2ModCommandArgs args, int from, char[] reason, int maxlen)
{
	JoinArgs(args, from, reason, maxlen);
}

public void Cmd_Ban(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	if (CountArgs(args) == 0 && IsPlayer(ctx.GetPlayerSlot().Get()))
	{
		if (DbReady(ctx))
			OpenBanPlayersMenu(ctx.GetPlayerSlot().Get());
		return;
	}
	if (CountArgs(args) < 2)
	{
		Reply(ctx, "%t", "Ban Usage");
		return;
	}
	if (!DbReady(ctx))
		return;

	char pattern[128], timeText[32], reason[256];
	GetArg(args, 1, pattern, sizeof(pattern));
	GetArg(args, 2, timeText, sizeof(timeText));
	ReadReason(args, 3, reason, sizeof(reason));
	int minutes = ReadTime(ctx, timeText);
	if (minutes < 0)
		return;

	CPlayerSlot target;
	int found = Source2ModTargeting.FindTarget(pattern, ctx.GetPlayerSlot(), Target_NoBots | Target_NoMulti | Target_Connected, target);
	if (found <= 0)
	{
		char error[128];
		Source2ModTargeting.GetTargetErrorPhrase(found, error, sizeof(error));
		Reply(ctx, "%t", error);
		return;
	}

	char steamId[32], name[MAX_NAME_LENGTH];
	Source2ModClients.GetAuthId(target, AuthIdForm_SteamID64, steamId, sizeof(steamId), false);
	if (steamId[0] == '\0')
	{
		Reply(ctx, "%t", "No SteamID Yet");
		return;
	}
	CServerSideClient(target).GetName(name, sizeof(name));

	// The SteamID only, as SourceMod's ban: an address can be shared (a
	// LAN, a café), and banning it is sm_banip's.
	int admin = ctx.GetPlayerSlot().Get();
	StoreBan(admin, steamId, "", name, minutes, reason);
	ShowBan(admin, name, minutes, reason);
	KickBanned(target.Get(), minutes == 0 ? 0 : Source2ModUtils.GetTime() + minutes * 60, reason);
}

bool LooksLikeIp(const char[] text)
{
	int dots = 0;
	for (int i = 0; text[i] != '\0'; i++)
	{
		if (text[i] == '.')
			dots++;
		else if (text[i] < '0' || text[i] > '9')
			return false;
	}
	return dots == 3;
}

public void Cmd_BanIp(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	if (CountArgs(args) < 2)
	{
		Reply(ctx, "%t", "BanIp Usage");
		return;
	}
	if (!DbReady(ctx))
		return;

	char pattern[128], timeText[32], reason[256];
	GetArg(args, 1, pattern, sizeof(pattern));
	GetArg(args, 2, timeText, sizeof(timeText));
	ReadReason(args, 3, reason, sizeof(reason));
	int minutes = ReadTime(ctx, timeText);
	if (minutes < 0)
		return;

	int admin = ctx.GetPlayerSlot().Get();
	char ip[64], name[MAX_NAME_LENGTH];

	if (LooksLikeIp(pattern))
	{
		Source2ModUtils.Copy(ip, sizeof(ip), pattern);
		Source2ModUtils.Copy(name, sizeof(name), pattern);
		StoreBan(admin, "", ip, "", minutes, reason);
		ShowBan(admin, name, minutes, reason);
		KickAddress(ip, minutes, reason);
		return;
	}

	CPlayerSlot target;
	int found = Source2ModTargeting.FindTarget(pattern, ctx.GetPlayerSlot(), Target_NoBots | Target_NoMulti | Target_Connected, target);
	if (found <= 0)
	{
		char error[128];
		Source2ModTargeting.GetTargetErrorPhrase(found, error, sizeof(error));
		Reply(ctx, "%t", error);
		return;
	}
	CServerSideClient client = CServerSideClient(target);
	client.GetIpAddress(ip, sizeof(ip));
	if (ip[0] == '\0')
	{
		Reply(ctx, "%t", "No Address");
		return;
	}
	client.GetName(name, sizeof(name));
	// The address only, as SourceMod's sm_banip.
	StoreBan(admin, "", ip, name, minutes, reason);
	ShowBan(admin, name, minutes, reason);
	KickAddress(ip, minutes, reason);
}

// Everybody on the address: an IP ban is for all of them.
void KickAddress(const char[] ip, int minutes, const char[] reason)
{
	char address[64];
	int expires = minutes == 0 ? 0 : Source2ModUtils.GetTime() + minutes * 60;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		CServerSideClient client = CServerSideClient(CPlayerSlot(i));
		if (!client.IsValid || client.IsFakePlayer)
			continue;
		client.GetIpAddress(address, sizeof(address));
		if (Source2ModUtils.Equal(address, ip))
			KickBanned(i, expires, reason);
	}
}

// Somebody who need not be on the server, by SteamID in any form.
public void Cmd_AddBan(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	if (CountArgs(args) < 2)
	{
		Reply(ctx, "%t", "AddBan Usage");
		return;
	}
	if (!DbReady(ctx))
		return;

	char typed[64], steamId[32], timeText[32], reason[256];
	GetArg(args, 1, typed, sizeof(typed));
	GetArg(args, 2, timeText, sizeof(timeText));
	ReadReason(args, 3, reason, sizeof(reason));
	if (!Source2ModClients.ConvertSteamId(typed, AuthIdForm_SteamID64, steamId, sizeof(steamId)))
	{
		Reply(ctx, "%t", "Bad SteamID", typed);
		return;
	}
	int minutes = ReadTime(ctx, timeText);
	if (minutes < 0)
		return;

	// Immunity, as targeting has it for players in game: nobody bans an admin
	// of higher immunity than their own.
	int admin = ctx.GetPlayerSlot().Get();
	if (IsPlayer(admin))
	{
		char adminSteamId[32];
		Source2ModPermissions.GetPlayerSteamID(CPlayerSlot(admin), adminSteamId, sizeof(adminSteamId));
		if (Source2ModPermissions.GetImmunity(steamId) > Source2ModPermissions.GetImmunity(adminSteamId))
		{
			Reply(ctx, "%t", "Unable to target");
			return;
		}
	}

	char name[MAX_NAME_LENGTH];
	CPlayerSlot online = Source2ModClients.FromSteamId(steamId);
	if (online.Get() >= 0)
		CServerSideClient(online).GetName(name, sizeof(name));
	else
		Source2ModUtils.Copy(name, sizeof(name), steamId);

	StoreBan(admin, steamId, "", online.Get() >= 0 ? name : "", minutes, reason);
	ShowBan(admin, name, minutes, reason);
	if (online.Get() >= 0)
		KickBanned(online.Get(), minutes == 0 ? 0 : Source2ModUtils.GetTime() + minutes * 60, reason);
}

/* ============================================================================
 *   Unbanning and the history
 * ========================================================================== */

// A SteamID in any form, or an address. @return false for neither
bool ReadKey(const char[] typed, char[] steamId, int steamLen, char[] ip, int ipLen)
{
	steamId[0] = '\0';
	ip[0] = '\0';
	if (Source2ModClients.ConvertSteamId(typed, AuthIdForm_SteamID64, steamId, steamLen))
		return true;
	if (LooksLikeIp(typed))
	{
		Source2ModUtils.Copy(ip, ipLen, typed);
		return true;
	}
	return false;
}

public void Cmd_Unban(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	if (CountArgs(args) < 1)
	{
		Reply(ctx, "%t", "Unban Usage");
		return;
	}
	if (!DbReady(ctx))
		return;

	char typed[64], steamId[32], ip[64];
	GetArg(args, 1, typed, sizeof(typed));
	if (!ReadKey(typed, steamId, sizeof(steamId), ip, sizeof(ip)))
	{
		Reply(ctx, "%t", "Bad Key", typed);
		return;
	}

	// Out of memory at once; the rows are marked, not deleted (baninfo).
	if (steamId[0] != '\0')
	{
		g_SteamBans.Remove(steamId);
		g_SteamReasons.Remove(steamId);
	}
	else
	{
		g_IpBans.Remove(ip);
		g_IpReasons.Remove(ip);
	}

	int admin = ctx.GetPlayerSlot().Get();
	char adminName[MAX_NAME_LENGTH], eAdmin[2 * MAX_NAME_LENGTH + 1], eKey[128], query[512];
	GetCallerName(admin, adminName, sizeof(adminName));
	g_Db.Escape(adminName, eAdmin, sizeof(eAdmin));
	g_Db.Escape(steamId[0] != '\0' ? steamId : ip, eKey, sizeof(eKey));
	Source2ModApi.Format(query, sizeof(query),
		"UPDATE " ... TABLE ... " SET removed = %d, removed_by = '%s' WHERE removed = 0 AND %s = '%s'",
		Source2ModUtils.GetTime(), eAdmin, steamId[0] != '\0' ? "steamid" : "ip", eKey);

	DataPack pack = new DataPack();
	pack.WriteCell(CallerId(ctx));
	pack.WriteCell(admin);
	pack.WriteString(typed);
	g_Db.Query(query, OnUnbanned, pack);
}

public void OnUnbanned(ISource2ModSQLQuery query, any data)
{
	DataPack pack = view_as<DataPack>(data);
	pack.Reset();
	int callerId = pack.ReadCell();
	int admin = pack.ReadCell();
	char typed[64];
	pack.ReadString(typed, sizeof(typed));
	delete pack;

	if (query == null)
	{
		ReplyLater(callerId, "%t", "Query Failed");
		return;
	}
	int lifted = query.GetAffectedRows();
	if (lifted == 0)
	{
		ReplyLater(callerId, "%t", "Not Banned", typed);
		return;
	}
	ReplyLater(callerId, "%t", "Unbanned", typed, lifted);
	if (HasHud() && g_Settings.hudToasts && callerId != CONSOLE_USERID)
	{
		CPlayerSlot cslot = Source2ModClients.FromUserId(callerId);
		if (cslot.Get() >= 0 && IsPlayer(cslot.Get()))
			CustomHud.ShowToast(cslot, HudToast_Success, "UNBANNED", typed, 4.0);
	}

	char adminName[MAX_NAME_LENGTH], adminSteamId[32];
	GetCallerName(admin, adminName, sizeof(adminName));
	GetCallerSteamId(admin, adminSteamId, sizeof(adminSteamId));
	Source2ModApi.Log("(%s) %s unbanned %s (%d bans)", adminSteamId, adminName, typed, lifted);
}

public void Cmd_BanInfo(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	if (CountArgs(args) < 1)
	{
		Reply(ctx, "%t", "BanInfo Usage");
		return;
	}
	if (!DbReady(ctx))
		return;

	char typed[64], steamId[32], ip[64], eKey[128], query[512];
	GetArg(args, 1, typed, sizeof(typed));
	if (!ReadKey(typed, steamId, sizeof(steamId), ip, sizeof(ip)))
	{
		Reply(ctx, "%t", "Bad Key", typed);
		return;
	}
	g_Db.Escape(steamId[0] != '\0' ? steamId : ip, eKey, sizeof(eKey));
	Source2ModApi.Format(query, sizeof(query),
		"SELECT id, steamid, ip, name, reason, admin_name, created, expires, removed, removed_by FROM " ... TABLE ... " WHERE %s = '%s' ORDER BY id DESC LIMIT 10",
		steamId[0] != '\0' ? "steamid" : "ip", eKey);

	DataPack pack = new DataPack();
	pack.WriteCell(CallerId(ctx));
	pack.WriteString(typed);
	g_Db.Query(query, OnBanInfo, pack);

	if (IsPlayer(ctx.GetPlayerSlot().Get()) && ctx.IsFromChat())
		Reply(ctx, "%t", "See Console");
}

public void OnBanInfo(ISource2ModSQLQuery query, any data)
{
	DataPack pack = view_as<DataPack>(data);
	pack.Reset();
	int callerId = pack.ReadCell();
	char typed[64];
	pack.ReadString(typed, sizeof(typed));
	delete pack;

	if (query == null)
	{
		ReplyLater(callerId, "%t", "Query Failed");
		return;
	}
	ISource2ModSQLResult rows = query.GetResultSet();
	if (rows == null || rows.GetRowCount() == 0)
	{
		ReplyLater(callerId, "%t", "No History", typed);
		return;
	}

	char line[768], steamId[32], ip[64], name[MAX_NAME_LENGTH], reason[256], admin[MAX_NAME_LENGTH], removedBy[MAX_NAME_LENGTH];
	char created[32], until[48], state[64];
	int now = Source2ModUtils.GetTime();
	Source2ModApi.Format(line, sizeof(line), "Bans of %s (newest first):", typed);
	ConsoleLater(callerId, line);
	while (rows.FetchRow())
	{
		int id = rows.GetInt(0);
		rows.GetString(1, steamId, sizeof(steamId));
		rows.GetString(2, ip, sizeof(ip));
		rows.GetString(3, name, sizeof(name));
		rows.GetString(4, reason, sizeof(reason));
		rows.GetString(5, admin, sizeof(admin));
		int createdAt = rows.GetInt(6);
		int expires = rows.GetInt(7);
		int removed = rows.GetInt(8);
		rows.GetString(9, removedBy, sizeof(removedBy));

		Source2ModUtils.FormatTime(created, sizeof(created), "%Y-%m-%d %H:%M", createdAt);
		if (expires == 0)
			Source2ModUtils.Copy(until, sizeof(until), "permanent");
		else
			Source2ModUtils.FormatTime(until, sizeof(until), "until %Y-%m-%d %H:%M", expires);

		if (removed != 0)
			Source2ModApi.Format(state, sizeof(state), "unbanned by %s", removedBy);
		else if (expires != 0 && expires <= now)
			Source2ModUtils.Copy(state, sizeof(state), "expired");
		else
			Source2ModUtils.Copy(state, sizeof(state), "ACTIVE");

		Source2ModApi.Format(line, sizeof(line), "  #%d  %s  %s  by %s  [%s]  %s%s%s  %s",
			id, created, until, admin, state,
			steamId[0] != '\0' ? steamId : "", (steamId[0] != '\0' && ip[0] != '\0') ? " " : "", ip,
			reason[0] != '\0' ? reason : "-");
		ConsoleLater(callerId, line);
		if (name[0] != '\0')
		{
			Source2ModApi.Format(line, sizeof(line), "        name: %s", name);
			ConsoleLater(callerId, line);
		}
	}
}

/* ============================================================================
 *   Ban Menu (Panorama HUD with CenterHtmlMenu fallback)
 * ========================================================================== */

public void Cmd_BanMenu(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	int slot = ctx.GetPlayerSlot().Get();
	if (!IsPlayer(slot))
	{
		Reply(ctx, "%t", "Ban Usage");
		return;
	}
	if (!DbReady(ctx))
		return;
	OpenBanPlayersMenu(slot);
}

void OpenBanPlayersMenu(int slot)
{
	if (HasHud() && g_Settings.hudMenu)
	{
		CloseBanHudMenu(slot);
		CustomHudMenu menu = new CustomHudMenu("BAN PLAYER");
		menu.Position = HudMenu_Left;
		menu.DimBackground = false;
		menu.CaptureInput = false;
		menu.CaptureWhenDead = true;

		char name[MAX_NAME_LENGTH], label[192];
		int count = 0;
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		{
			CCSPlayerController p = CCSPlayerController.FromSlot(CPlayerSlot(i));
			if (p == NULL_ENTITY || p.IsBot())
				continue;
			p.GetPlayerName(name, sizeof(name));
			bool immune = (i == slot) || !Source2ModPermissions.CanTarget(CPlayerSlot(slot), CPlayerSlot(i));
			int team = p.GetTeam();
			Source2ModApi.Format(label, sizeof(label), "%s\n%s", name, immune ? "IMMUNE" : (team == CS_TEAM_CT ? "CT" : (team == CS_TEAM_T ? "T" : "SPEC")));
			menu.AddOption(label, HudBan_Player, Source2ModClients.GetUserId(CPlayerSlot(i)), immune);
			count++;
		}
		if (count == 0)
			menu.AddOption("No players available", HudBan_Player, -1, true);
		g_BanHudMenu[slot] = menu;
		menu.Open(CPlayerSlot(slot));
		return;
	}

	CenterHtmlMenu menu = new CenterHtmlMenu("Ban Player");
	menu.PostSelect = PostSelect_Close;
	menu.OnEnd(BanMenu_End);
	char name[MAX_NAME_LENGTH];
	int count = 0;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		CCSPlayerController p = CCSPlayerController.FromSlot(CPlayerSlot(i));
		if (p == NULL_ENTITY || p.IsBot())
			continue;
		p.GetPlayerName(name, sizeof(name));
		bool immune = (i == slot) || !Source2ModPermissions.CanTarget(CPlayerSlot(slot), CPlayerSlot(i));
		menu.AddMenuOption(name, HtmlBan_Player, Source2ModClients.GetUserId(CPlayerSlot(i)), immune);
		count++;
	}
	if (count == 0)
		menu.AddMenuOption("No players available", HtmlBan_Player, -1, true);
	Source2ModMenus.OpenCenterHtmlMenu(CCSPlayerController.FromSlot(CPlayerSlot(slot)), menu);
}

public void BanMenu_End(CCSPlayerController player, CenterHtmlMenu menu, CenterHtmlMenuEnd reason)
{
	delete menu;
}

public void HudBan_Player(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	if (data < 0)
	{
		CloseBanHudMenu(slot);
		return;
	}
	g_BanMenuTarget[slot] = data;
	Source2ModScheduler.NextFrame(Task_OpenBanDuration, Source2ModClients.GetUserId(CPlayerSlot(slot)));
}

public void HtmlBan_Player(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	if (data < 0)
		return;
	g_BanMenuTarget[slot] = data;
	Source2ModScheduler.NextFrame(Task_OpenBanDuration, Source2ModClients.GetUserId(CPlayerSlot(slot)));
}

public void Task_OpenBanDuration(any userId)
{
	CPlayerSlot s = Source2ModClients.FromUserId(userId);
	if (s.Get() >= 0 && IsPlayer(s.Get()))
		OpenBanDurationMenu(s.Get());
}

void OpenBanDurationMenu(int slot)
{
	bool canPerm = Source2ModPermissions.PlayerHasPermission(CPlayerSlot(slot), PERM_PERMANENT);
	if (HasHud())
	{
		CloseBanHudMenu(slot);
		CustomHudMenu menu = new CustomHudMenu("BAN DURATION");
		menu.Position = HudMenu_Left;
		menu.Grid = true;
		menu.DimBackground = false;
		menu.CaptureInput = false;
		menu.CaptureWhenDead = true;
		char label[48];
		for (int i = 0; i < sizeof(g_BanDurations); i++)
		{
			bool disabled = (g_BanDurations[i] == 0 && !canPerm);
			Source2ModApi.Format(label, sizeof(label), "%s\n%s", g_BanDurationLabels[i], g_BanDurations[i] == 0 ? "FOREVER" : "DURATION");
			menu.AddOption(label, HudBan_Duration, g_BanDurations[i], disabled);
		}
		g_BanHudMenu[slot] = menu;
		menu.Open(CPlayerSlot(slot));
		return;
	}

	CenterHtmlMenu menu = new CenterHtmlMenu("Ban Duration");
	menu.PostSelect = PostSelect_Close;
	menu.OnEnd(BanMenu_End);
	for (int i = 0; i < sizeof(g_BanDurations); i++)
		menu.AddMenuOption(g_BanDurationLabels[i], HtmlBan_Duration, g_BanDurations[i], g_BanDurations[i] == 0 && !canPerm);
	Source2ModMenus.OpenCenterHtmlMenu(CCSPlayerController.FromSlot(CPlayerSlot(slot)), menu);
}

public void HudBan_Duration(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	g_BanMenuMinutes[slot] = data;
	Source2ModScheduler.NextFrame(Task_OpenBanReason, Source2ModClients.GetUserId(CPlayerSlot(slot)));
}

public void HtmlBan_Duration(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	g_BanMenuMinutes[slot] = data;
	Source2ModScheduler.NextFrame(Task_OpenBanReason, Source2ModClients.GetUserId(CPlayerSlot(slot)));
}

public void Task_OpenBanReason(any userId)
{
	CPlayerSlot s = Source2ModClients.FromUserId(userId);
	if (s.Get() >= 0 && IsPlayer(s.Get()))
		OpenBanReasonMenu(s.Get());
}

void OpenBanReasonMenu(int slot)
{
	if (HasHud())
	{
		CloseBanHudMenu(slot);
		CustomHudMenu menu = new CustomHudMenu("BAN REASON");
		menu.Position = HudMenu_Left;
		menu.DimBackground = false;
		menu.CaptureInput = false;
		menu.CaptureWhenDead = true;
		char label[64];
		for (int i = 0; i < sizeof(g_BanReasons); i++)
		{
			Source2ModApi.Format(label, sizeof(label), "%s\nREASON", g_BanReasons[i]);
			menu.AddOption(label, HudBan_Reason, i);
		}
		g_BanHudMenu[slot] = menu;
		menu.Open(CPlayerSlot(slot));
		return;
	}

	CenterHtmlMenu menu = new CenterHtmlMenu("Ban Reason");
	menu.PostSelect = PostSelect_Close;
	menu.OnEnd(BanMenu_End);
	for (int i = 0; i < sizeof(g_BanReasons); i++)
		menu.AddMenuOption(g_BanReasons[i], HtmlBan_Reason, i);
	Source2ModMenus.OpenCenterHtmlMenu(CCSPlayerController.FromSlot(CPlayerSlot(slot)), menu);
}

public void HudBan_Reason(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	CloseBanHudMenu(slot);
	ExecuteMenuBan(slot, data);
}

public void HtmlBan_Reason(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	ExecuteMenuBan(player.GetSlot(), data);
}

void ExecuteMenuBan(int admin, int reasonIndex)
{
	if (!g_DbReady || !Source2ModPermissions.PlayerHasPermission(CPlayerSlot(admin), PERM_BAN))
		return;
	int minutes = g_BanMenuMinutes[admin];
	if (minutes == 0 && !Source2ModPermissions.PlayerHasPermission(CPlayerSlot(admin), PERM_PERMANENT))
		return;

	CPlayerSlot target = Source2ModClients.FromUserId(g_BanMenuTarget[admin]);
	if (target.Get() < 0 || !IsPlayer(target.Get()))
		return;
	if (target.Get() != admin && !Source2ModPermissions.CanTarget(CPlayerSlot(admin), target))
		return;

	char steamId[32], name[MAX_NAME_LENGTH], reason[64];
	Source2ModClients.GetAuthId(target, AuthIdForm_SteamID64, steamId, sizeof(steamId), false);
	if (steamId[0] == '\0')
		return;
	CServerSideClient(target).GetName(name, sizeof(name));
	if (reasonIndex >= 0 && reasonIndex < sizeof(g_BanReasons))
		Source2ModUtils.Copy(reason, sizeof(reason), g_BanReasons[reasonIndex]);
	else
		reason[0] = '\0';

	StoreBan(admin, steamId, "", name, minutes, reason);
	ShowBan(admin, name, minutes, reason);
	KickBanned(target.Get(), minutes == 0 ? 0 : Source2ModUtils.GetTime() + minutes * 60, reason);
}
