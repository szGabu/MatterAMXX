#include <amxmodx>

#if AMXX_VERSION_NUM < 183
#assert "AMX Mod X versions 1.8.2 and below are not supported. Please upgrade your shit."
#endif

#include <fakemeta>
#include <fake_rcon>
#include <matteramxx>
#include <regex>

#define PLUGIN_NAME        "MatterAMXX Lag Checker"
#define PLUGIN_AUTHOR      "szGabu"

#define REGEX_STATUS       "LB\s*(\d*\.\d*)\s*\d*\.\d*\s*\d*\.\d*\s*\d*\s*\d*\s*(\d*\.\d*)"

// model that must never exist, precaching it outside of a spawn function raises a fatal Host_Error
#define CRASH_MODEL        "models/matteramxx/force_restart_do_not_create.mdl"

#define TASK_HUD_ANNOUNCE  48151

enum _:RestartModes
{
    RESTART_MODE_DISABLED = 0,  // only notify, never restart
    RESTART_MODE_CHANGELEVEL,   // announce on intermission, crash on server_changelevel()
    RESTART_MODE_IMMEDIATE      // crash as soon as the lag is detected
}

#pragma semicolon 1

static g_cvarEnabled;
static g_cvarComputeThreshold;
static g_cvarFramesThreshold;
static g_cvarLossThreshold;
static g_cvarSendAllStatus;
static g_cvarToPing;
static g_cvarRestartMode;

static bool:g_bEnabled;
static g_iComputeThreshold;
static g_iFramesThreshold;
static g_iLossThreshold;
static bool:g_bSendAllStatus;
static g_szToPing[MAX_NAME_LENGTH];
static g_iRestartMode;

static g_iPluginFlags;

new bool:g_bRestartScheduled = false;
new bool:g_bIntermission = false;

new Regex:g_hStatusPattern;

public plugin_init()
{
    register_plugin(PLUGIN_NAME, MATTERAMXX_PLUGIN_VERSION, PLUGIN_AUTHOR);

    register_clcmd("say", "ClientCommand_Say");
    register_clcmd("say_team", "ClientCommand_Say");

    register_message(SVC_INTERMISSION, "Message_Intermission");

    g_cvarEnabled = create_cvar("amx_matter_lagchecker_enabled", "1", FCVAR_NONE, "Enable the sub-plugin.", true, 0.0, true, 1.0);
    g_cvarToPing = create_cvar("amx_matter_lagchecker_ping_this_person", "", FCVAR_PROTECTED, "You can add a ping format for any protocol, for example, to ping you when the server is lagging. For Discord you can use seomthing like <@youruniqueid>, other protocols may use other formats.");
    g_cvarSendAllStatus = create_cvar("amx_matter_lagchecker_send_all_status", "0", FCVAR_NONE, "Enable if you want to send a message every time a player complains about lag, even if the server is lagging or not.", true, 0.0, true, 1.0);
    g_cvarComputeThreshold = create_cvar("amx_matter_lagchecker_cpu_threshold", "75", FCVAR_NONE, "If CPU percent is above this, send an alert.", true, 0.0, true, 100.0);
    g_cvarFramesThreshold = create_cvar("amx_matter_lagchecker_fps_threshold", "30", FCVAR_NONE, "If FPS percent (based on sys_ticrate) is below this, send an alert.", true, 0.0, true, 100.0);
    g_cvarLossThreshold = create_cvar("amx_matter_lagchecker_loss_threshold", "5", FCVAR_NONE, "Packet loss percent considered problematic. If the player complaining is above this, they are told their connection is the problem. If the average loss of all players is above this, an alert is sent (the server network may be the problem). 0 disables loss checks.", true, 0.0, true, 100.0);
    g_cvarRestartMode = create_cvar("amx_matter_lagchecker_restart_mode", "1", FCVAR_NONE, "What to do when the server can't keep up. 0 = Only notify, never restart. 1 = Announce the restart during intermission and force a crash when the map changes. 2 = Force a crash immediately. Crashing is intended to be used with a process manager or -autorestart so the server comes back up.", true, 0.0, true, 2.0);
    AutoExecConfig();

    register_dictionary("matteramxx.txt");
}

public plugin_end()
{
    if(g_hStatusPattern)
        regex_free(g_hStatusPattern);
}

public OnConfigsExecuted()
{
    create_cvar("amx_matter_lagchecker_version", MATTERAMXX_PLUGIN_VERSION, FCVAR_SERVER);

    bind_pcvar_num(g_cvarEnabled, g_bEnabled);
    bind_pcvar_string(g_cvarToPing, g_szToPing, charsmax(g_szToPing));
    bind_pcvar_num(g_cvarSendAllStatus, g_bSendAllStatus);
    bind_pcvar_num(g_cvarComputeThreshold, g_iComputeThreshold);
    bind_pcvar_num(g_cvarFramesThreshold, g_iFramesThreshold);
    bind_pcvar_num(g_cvarLossThreshold, g_iLossThreshold);
    bind_pcvar_num(g_cvarRestartMode, g_iRestartMode);

    if(g_bEnabled)
    {
        new iMasterPluginIndex = is_plugin_loaded("MatterAMXX");
        if(iMasterPluginIndex > -1)
        {
            g_iPluginFlags = plugin_flags();
            
            if(g_iPluginFlags & AMX_FLAG_DEBUG)
            {
                server_print("[DEBUG] %s::plugin_cfg() - Plugin is enabled.", __BINARY__);
                server_print("[DEBUG] %s::plugin_cfg() - Finished plugin_cfg()", __BINARY__);
            }

            g_hStatusPattern = regex_compile_ex(REGEX_STATUS);
        }
        else
            set_fail_state("This plugin requires MatterAMXX to be loaded.");
    }
    else
        pause("ad");
}

public ClientCommand_Say(iClient)
{
    new sMessage[MESSAGE_LENGTH];
    read_args(sMessage, charsmax(sMessage));

    if (empty(sMessage))
        return PLUGIN_CONTINUE;

    if(iClient)
    {
        if(g_iPluginFlags & AMX_FLAG_DEBUG)
            server_print("[DEBUG] %s::ClientCommand_Say() - Message is: %s", __BINARY__, sMessage);

        if(containi(sMessage, "lag") != -1)
        {
            if(g_bRestartScheduled)
                client_print(0, print_chat, "* %L", LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_RESTART_SCHEDULE");
            else
                set_task(2.0, "Task_ExecuteLagCheck", iClient); //fixes SZ_GetSpace: tried to write to an uninitialized sizebuf_t: ???
        }
    }

    return PLUGIN_CONTINUE;
}

public Task_ExecuteLagCheck(iClient)
{
    // another complaint may have already scheduled the restart
    if(g_bRestartScheduled)
        return;

    new szStats[MESSAGE_LENGTH];
    
    fake_rcon(szStats, sizeof(szStats), "stats");

    replace_all(szStats, charsmax(szStats), "^n", "LB");

    new szComputeField[16], szFramesField[16];
    new Regex:hHandle = Regex:regex_match_c(szStats, g_hStatusPattern);
    if(hHandle > REGEX_NO_MATCH)
    {
        regex_substr(g_hStatusPattern, 1, szComputeField, charsmax(szComputeField));
        regex_substr(g_hStatusPattern, 2, szFramesField, charsmax(szFramesField));

        new Float:fCpuPercent = str_to_float(szComputeField);
        new Float:iFpsValue = str_to_float(szFramesField);

        //my source is that I made it the fuck out
        new Float:fIdealTicrate = get_cvar_num("sys_ticrate")*0.90;
        new iComparedFpsValue = floatround((iFpsValue/fIdealTicrate)*100);

        new iAverageLoss = GetAveragePlayerLoss();
        new bool:bNetworkLossy = g_iLossThreshold > 0 && iAverageLoss > g_iLossThreshold;

        if(g_iPluginFlags & AMX_FLAG_DEBUG)
        {
            server_print("[DEBUG] %s::Task_ExecuteLagCheck() - Ideal desired FPS is: %d", __BINARY__, floatround(fIdealTicrate));
            server_print("[DEBUG] %s::Task_ExecuteLagCheck() - Server is running at an ideal %d%% of the desired FPS", __BINARY__, iComparedFpsValue);
            server_print("[DEBUG] %s::Task_ExecuteLagCheck() - Average player loss is %d%%", __BINARY__, iAverageLoss);
        }

        new szMatterMessage[MESSAGE_LENGTH];

        if(floatround(fCpuPercent) > g_iComputeThreshold || iComparedFpsValue < g_iFramesThreshold)
        {
            formatex(szMatterMessage, charsmax(szMatterMessage), "%s %L %L", g_szToPing, LANG_SERVER, "MATTERAMXX_PLUGIN_LAG_STATS", floatround(fCpuPercent), floatround(iFpsValue), LANG_SERVER, "MATTERAMXX_PLUGIN_LAG_NOTIF");
            if(bNetworkLossy)
                format(szMatterMessage, charsmax(szMatterMessage), "%s %L", szMatterMessage, LANG_SERVER, "MATTERAMXX_PLUGIN_LAG_NETWORK_LOSS", iAverageLoss);
            matteramxx_send_message(szMatterMessage, _, _, true);

            switch(g_iRestartMode)
            {
                case RESTART_MODE_CHANGELEVEL:
                {
                    client_print(0, print_chat, "* %L %L", LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_STATS", floatround(fCpuPercent), floatround(iFpsValue), LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_RESTART_SCHEDULE");
                    g_bRestartScheduled = true;

                    // intermission already started, announce right away
                    if(g_bIntermission)
                        StartRestartAnnouncement();
                }
                case RESTART_MODE_IMMEDIATE:
                {
                    ForceServerCrash();
                }
                default:
                {
                    client_print(0, print_chat, "* %L %L", LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_STATS", floatround(fCpuPercent), floatround(iFpsValue), LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_NOTIF");
                }
            }
        }
        else
        {
            if(g_bSendAllStatus || bNetworkLossy)
            {
                formatex(szMatterMessage, charsmax(szMatterMessage), "%s* %L", bNetworkLossy ? g_szToPing : "", LANG_SERVER, "MATTERAMXX_PLUGIN_LAG_STATS", floatround(fCpuPercent), floatround(iFpsValue));
                if(bNetworkLossy)
                    format(szMatterMessage, charsmax(szMatterMessage), "%s %L", szMatterMessage, LANG_SERVER, "MATTERAMXX_PLUGIN_LAG_NETWORK_LOSS", iAverageLoss);
                matteramxx_send_message(szMatterMessage, _, _, true);
            }

            if(bNetworkLossy)
                client_print(0, print_chat, "* %L %L", LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_STATS", floatround(fCpuPercent), floatround(iFpsValue), LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_NETWORK_LOSS", iAverageLoss);
            else
                client_print(0, print_chat, "* %L %L", LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_STATS", floatround(fCpuPercent), floatround(iFpsValue), LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_STFU");
        }

        // let the player who complained know about their own connection
        if(g_iLossThreshold > 0 && is_user_connected(iClient) && !is_user_bot(iClient))
        {
            new iPing, iLoss;
            get_user_ping(iClient, iPing, iLoss);

            if(g_iPluginFlags & AMX_FLAG_DEBUG)
                server_print("[DEBUG] %s::Task_ExecuteLagCheck() - Client %d has %dms ping and %d%% loss", __BINARY__, iClient, iPing, iLoss);

            if(iLoss > g_iLossThreshold && !bNetworkLossy)
                client_print(iClient, print_chat, "* %L", iClient, "MATTERAMXX_PLUGIN_LAG_PLAYER_LOSS", iLoss, iPing);
        }
    }
    else
    {
        if(g_iPluginFlags & AMX_FLAG_DEBUG)
            server_print("[DEBUG] %s::Task_ExecuteLagCheck() - Failure to check regex match", __BINARY__);
    }
}

public Message_Intermission()
{
    g_bIntermission = true;

    if(g_bRestartScheduled)
        StartRestartAnnouncement();
}

public server_changelevel(szMap[])
{
    if(g_bRestartScheduled)
    {
        if(g_iPluginFlags & AMX_FLAG_DEBUG)
            server_print("[DEBUG] %s::server_changelevel() - Restart is scheduled, crashing instead of changing to %s", __BINARY__, szMap);

        ForceServerCrash();
    }

    return PLUGIN_CONTINUE;
}

StartRestartAnnouncement()
{
    if(task_exists(TASK_HUD_ANNOUNCE))
        return;

    Task_AnnounceRestart();
    set_task(3.0, "Task_AnnounceRestart", TASK_HUD_ANNOUNCE, _, _, "b");
}

public Task_AnnounceRestart()
{
    // hold time slightly above the repeat interval so the message doesn't flicker
    set_hudmessage(255, 64, 64, -1.0, 0.25, 0, 0.0, 3.1, 0.0, 0.0, -1);
    show_hudmessage(0, "%L", LANG_PLAYER, "MATTERAMXX_PLUGIN_LAG_RESTART_HUD");
}

ForceServerCrash()
{
    remove_task(TASK_HUD_ANNOUNCE);

    log_amx("Forcing a server crash to restart the server due to lag.");

    // precaching outside of a spawn function (and a model that doesn't exist) raises a fatal Host_Error,
    // the dedicated server shuts down with a non-zero exit code so process managers/-autorestart bring it back
    engfunc(EngFunc_PrecacheModel, CRASH_MODEL);

    // fallback, should never be reached
    server_cmd("quit");
    server_exec();
}

GetAveragePlayerLoss()
{
    new iPlayers[MAX_PLAYERS], iPlayerCount;
    get_players(iPlayers, iPlayerCount, "ch");

    if(!iPlayerCount)
        return 0;

    new iPing, iLoss, iTotalLoss;
    for(new i = 0; i < iPlayerCount; i++)
    {
        get_user_ping(iPlayers[i], iPing, iLoss);
        iTotalLoss += iLoss;
    }

    return iTotalLoss / iPlayerCount;
}

stock empty(const string[])
{
    return !string[0];
}
