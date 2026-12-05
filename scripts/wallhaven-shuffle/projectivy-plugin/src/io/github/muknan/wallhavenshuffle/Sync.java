package io.github.muknan.wallhavenshuffle;

import android.app.ActivityManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;
import android.os.PowerManager;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArrayList;

/**
 * Sync with the service (api/sync): this TV's settings (which the remote and the Windows app can change too), the
 * shared playlists, what the TV shows, and commands from the remote. It works without sync as well: the settings are
 * always kept here, and sync only mirrors them.
 *
 * A background thread checks in every 10 s while the screen is on and the plugin is in use (every 1.5 s while a remote
 * is open, once a minute with no connection), with one small request; the playlists come down only when they changed.
 */
final class Sync {
    static final String VERSION = "1.26";

    // ---- settings (always local; mirrored to the service when paired)

    private static TvSettings cachedSettings;

    static synchronized TvSettings settings(Context c) {
        if (cachedSettings != null) return cachedSettings.copy();
        SharedPreferences p = ListStore.prefs(c);
        String raw = p.getString("settings_json", "");
        TvSettings s = null;
        if (!raw.isEmpty()) {
            try { s = fromJson(new JSONObject(raw)); } catch (Exception e) { Log.w(ListStore.TAG, "settings unreadable, starting over: " + e); }
        }
        if (s == null) s = migrate(p);
        cachedSettings = s.clean();
        return cachedSettings.copy();
    }

    /** Saves settings. local = changed on this TV (they go to the service at the next check-in). */
    static void saveSettings(Context c, TvSettings s, boolean local) {
        TvSettings before = settings(c);
        s.clean();
        synchronized (Sync.class) {
            cachedSettings = s.copy();
            SharedPreferences.Editor e = ListStore.prefs(c).edit().putString("settings_json", toJson(s).toString());
            if (local) e.putBoolean("settings_dirty", true).putInt("settings_gen", ListStore.prefs(c).getInt("settings_gen", 0) + 1);
            e.apply();
        }
        settingsChanged(c, before, s);
        if (local) kick(c);
    }

    // What changing settings sets off: a new list for new filters, a new wallpaper for new sources.
    private static void settingsChanged(Context c, TvSettings a, TvSettings b) {
        if (!a.listQuery().equals(b.listQuery()) || !ListStore.server(c).isEmpty() && !ListStore.prefs(c).getString("list_for", "").equals(b.listQuery()))
            ListStore.refreshNow(c, null);
        if (b.mostfavOn() && (!a.mostfavQuery().equals(b.mostfavQuery()) || !a.mostfavOn()) && !ListStore.server(c).isEmpty())
            ListStore.refreshNow(c, ListStore.MOSTFAV, null);
        boolean range = a.mfFav != b.mfFav || a.mfFavmax != b.mfFavmax, order = !a.mfOrder.equals(b.mfOrder), sort = !a.sort.equals(b.sort);
        boolean newPool = !a.sources.equals(b.sources) || a.maxw != b.maxw || (range && b.mostfavOn()) || (sort && b.wallhavenOn());
        // A new order or sort starts a new round, so Most first begins at the most favourited one (as on the PC).
        if ((order && b.mostfavOn()) || (sort && b.wallhavenOn())) ListStore.prefs(c).edit().putString("round", "").apply();
        // Resuming, or no longer keeping one, starts the interval again from now (as on the PC): the next change is a
        // whole "Change every" away, not due at once because the last one was long ago.
        if ((a.paused && !b.paused) || (!a.keep.isEmpty() && b.keep.isEmpty())) ListStore.prefs(c).edit().putLong("changed_at", System.currentTimeMillis()).apply();
        if (newPool && !b.paused && b.keep.isEmpty()) ShuffleService.skipWait(c);
        if (newPool || a.paused != b.paused || !a.keep.equals(b.keep) || a.every != b.every || order || range) statusChanged(c);
        notifyListeners();
    }

    // Before sync, the settings were a list address and a width: carry those over (the same list as before).
    private static TvSettings migrate(SharedPreferences p) {
        TvSettings s = TvSettings.defaults();
        s.maxw = p.getInt("max_width", 3840) > 0 ? 3840 : 0;
        String url = p.getString("list_url", "");
        if (!url.isEmpty()) {
            try {
                Uri u = Uri.parse(url);
                if (u.getQueryParameter("range") != null) s.range = u.getQueryParameter("range");
                String at = u.getQueryParameter("atleast");
                if (at != null) for (String k : TvSettings.QUALITY_SIZE.keySet()) if (TvSettings.QUALITY_SIZE.get(k).equals(at)) s.quality = k;
                if (u.getQueryParameter("ratios") != null) s.ratio = u.getQueryParameter("ratios");
                if (u.getQueryParameter("cats") != null) s.cats = u.getQueryParameter("cats");
                if (u.getQueryParameter("fav") != null) s.fav = Integer.parseInt(u.getQueryParameter("fav"));
                if (u.getQueryParameter("q") != null) s.q = u.getQueryParameter("q");
            } catch (Exception e) { Log.w(ListStore.TAG, "couldn't read the old list address: " + e); }
        }
        return s;
    }

    static TvSettings fromJson(JSONObject o) {
        TvSettings s = new TvSettings();
        JSONArray src = o.optJSONArray("sources");
        if (src != null) for (int i = 0; i < src.length(); i++) s.sources.add(src.optString(i));
        JSONObject f = o.optJSONObject("filters");
        if (f != null) {
            s.quality = f.optString("quality", s.quality); s.ratio = f.optString("ratio", s.ratio); s.range = f.optString("range", s.range);
            s.cats = f.optString("cats", s.cats); s.q = f.optString("q", ""); s.fav = f.optInt("fav", s.fav); s.maxw = f.optInt("maxw", s.maxw);
        }
        s.sort = o.optString("sort", "toplist");
        JSONObject m = o.optJSONObject("mostfav");
        if (m != null) { s.mfFav = m.optInt("fav", 250); s.mfFavmax = m.optInt("favmax", 0); s.mfOrder = m.optString("order", "top"); }
        s.every = o.optInt("every", s.every);
        s.paused = o.optBoolean("paused", false);
        s.keep = o.optString("keep", "");
        return s;
    }

    static JSONObject toJson(TvSettings s) {
        try {
            JSONObject f = new JSONObject().put("quality", s.quality).put("ratio", s.ratio).put("range", s.range).put("cats", s.cats)
                .put("q", s.q).put("fav", s.fav).put("maxw", s.maxw);
            JSONObject m = new JSONObject().put("fav", s.mfFav).put("favmax", s.mfFavmax).put("order", s.mfOrder);
            return new JSONObject().put("sources", new JSONArray(s.sources)).put("sort", s.sort).put("filters", f).put("mostfav", m).put("every", s.every)
                .put("paused", s.paused).put("keep", s.keep);
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    // ---- the shared document (playlists, devices), cached in doc.json

    private static JSONObject doc;
    private static long docStamp = -1;

    private static File docFile(Context c) { return new File(c.getFilesDir(), "doc.json"); }

    static synchronized JSONObject doc(Context c) {
        File f = docFile(c);
        long stamp = f.exists() ? f.lastModified() * 31 + f.length() : 0;
        if (stamp == docStamp && doc != null) return doc;
        JSONObject d = null;
        if (stamp != 0) {
            try (InputStream in = new FileInputStream(f)) { d = new JSONObject(new String(readAll(in), StandardCharsets.UTF_8)); }
            catch (Exception e) { Log.w(ListStore.TAG, "couldn't read the playlists: " + e); }
        }
        doc = d != null ? d : new JSONObject();
        docStamp = stamp;
        return doc;
    }

    private static synchronized void saveDoc(Context c, JSONObject d) {
        File tmp = new File(c.getFilesDir(), "doc.json.new"), f = docFile(c);
        try (OutputStream out = new FileOutputStream(tmp)) { out.write(d.toString().getBytes(StandardCharsets.UTF_8)); }
        catch (Exception e) { Log.w(ListStore.TAG, "couldn't save the playlists: " + e); return; }
        if (!tmp.renameTo(f)) { f.delete(); tmp.renameTo(f); }
        doc = d;
        docStamp = f.lastModified() * 31 + f.length();
    }

    /** A playlist ("fav", "hidden" or one of yours) from the cached document, or null. */
    static JSONObject playlist(Context c, String id) {
        JSONArray pls = doc(c).optJSONArray("playlists");
        if (pls == null) return null;
        for (int i = 0; i < pls.length(); i++) { JSONObject p = pls.optJSONObject(i); if (p != null && id.equals(p.optString("id"))) return p; }
        return null;
    }

    /** The playlists you made (not Favourites or Hidden), in order. */
    static List<JSONObject> ownPlaylists(Context c) {
        List<JSONObject> out = new ArrayList<>();
        JSONArray pls = doc(c).optJSONArray("playlists");
        if (pls != null) for (int i = 0; i < pls.length(); i++) { JSONObject p = pls.optJSONObject(i); if (p != null && p.optString("kind").isEmpty()) out.add(p); }
        return out;
    }

    static List<Shuffle.Item> items(Context c, String plId) {
        List<Shuffle.Item> out = new ArrayList<>();
        JSONObject p = playlist(c, plId);
        JSONArray items = p == null ? null : p.optJSONArray("items");
        if (items != null) for (int i = 0; i < items.length(); i++) { Shuffle.Item w = item(items.optJSONObject(i)); if (w != null) out.add(w); }
        return out;
    }

    static boolean contains(Context c, String plId, String wallId) {
        for (Shuffle.Item w : items(c, plId)) if (w.id.equals(wallId)) return true;
        return false;
    }

    static Set<String> hiddenIds(Context c) {
        Set<String> out = new HashSet<>();
        for (Shuffle.Item w : items(c, "hidden")) out.add(w.id);
        return out;
    }

    /** A playlist entry ({id, ext, res, fav}) as a wallpaper this plugin can hand Projectivy. */
    static Shuffle.Item item(JSONObject o) {
        if (o == null) return null;
        String id = o.optString("id");
        if (!id.matches("[a-z0-9]{4,12}")) return null;
        String ext = "png".equals(o.optString("ext")) ? "png" : "jpg", res = o.optString("res");
        int width = 0;
        try { width = Integer.parseInt(res.substring(0, res.indexOf('x'))); } catch (Exception ignored) { }
        return new Shuffle.Item(id, "https://w.wallhaven.cc/full/" + id.substring(0, 2) + "/wallhaven-" + id + "." + ext,
            "https://wallhaven.cc/w/" + id, res, width, o.optInt("fav"));
    }

    static JSONObject itemJson(Shuffle.Item w) {
        try {
            return new JSONObject().put("id", w.id).put("ext", w.image.endsWith(".png") ? "png" : "jpg").put("res", w.resolution).put("fav", w.favorites);
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    // ---- pairing and signing out

    static boolean paired(Context c) { return !ListStore.prefs(c).getString("sync_token", "").isEmpty(); }
    static String deviceName(Context c) { return ListStore.prefs(c).getString("sync_name", ""); }

    /** Asks for a pairing code: {code, claim, expires}. Network: call off the main thread. */
    static JSONObject startPairing(Context c) throws Exception {
        JSONObject b = new JSONObject().put("kind", "tv").put("name", "TV").put("settings", toJson(settings(c)));
        return call(c, "pair", b, false);
    }

    /** True once the code was approved (and this TV is now paired). */
    static boolean claim(Context c, String claim) throws Exception {
        JSONObject r = call(c, "claim", new JSONObject().put("claim", claim), false);
        String token = r.optString("token");
        if (token.isEmpty()) return false;
        ListStore.prefs(c).edit().putString("sync_token", token).putString("sync_id", r.optString("id")).putString("sync_name", r.optString("name"))
            .putString("sync_server", ListStore.server(c))
            .putInt("doc_v", -1).putInt("cmd_seq", 0).putBoolean("settings_dirty", false).remove("settings_synced").putString("st_hash", "").apply();
        Log.i(ListStore.TAG, "paired as " + r.optString("name"));
        kick(c);
        return true;
    }

    static void signOut(Context c) {
        final String token = ListStore.prefs(c).getString("sync_token", "");
        ListStore.prefs(c).edit().remove("sync_token").remove("sync_id").remove("sync_name").putInt("doc_v", -1).apply();
        notifyListeners();
        if (token.isEmpty()) return;
        new Thread(() -> { try { request(c, "forget", new JSONObject(), token); } catch (Exception ignored) { } }, "sync-signout").start();
    }

    /** Sends changes to the playlists ({op: add|remove|...}); the cached document follows. Off the main thread. */
    static String op(Context c, JSONObject... ops) {
        try {
            JSONArray arr = new JSONArray();
            for (JSONObject o : ops) arr.put(o);
            JSONObject r = call(c, "op", new JSONObject().put("ops", arr), true);
            JSONObject d = r.optJSONObject("doc");
            if (d != null) { saveDoc(c, d); ListStore.prefs(c).edit().putInt("doc_v", d.optInt("v")).apply(); afterDoc(c); }
            JSONArray errors = r.optJSONArray("errors");
            return errors != null && errors.length() > 0 ? errors.optJSONObject(0).optString("error") : null;
        } catch (Exception e) {
            return e.getMessage();
        }
    }

    // ---- the check-in loop

    interface Listener { void changed(); }
    private static final CopyOnWriteArrayList<Listener> listeners = new CopyOnWriteArrayList<>();
    static void listen(Listener l) { listeners.add(l); }
    static void unlisten(Listener l) { listeners.remove(l); }
    private static void notifyListeners() { for (Listener l : listeners) l.changed(); }

    private static final Object loop = new Object();
    private static Thread thread;
    private static int users;           // the service and the settings screen each hold the loop while they're alive
    private static boolean poke;
    private static volatile boolean live, reachable = true;

    static boolean reachable() { return reachable; }

    static void hold(Context context) {
        final Context c = context.getApplicationContext();
        synchronized (loop) {
            users++;
            if (thread != null) { loop.notifyAll(); return; }
            thread = new Thread(() -> run(c), "sync");
            thread.setDaemon(true);
            thread.start();
        }
    }

    static void release() {
        synchronized (loop) { users = Math.max(0, users - 1); loop.notifyAll(); }
    }

    // Whether Projectivy's home screen is showing. Projectivy connects to the plugin only to ask for a wallpaper and
    // lets go a moment later, so being connected isn't it. What is: while its home screen shows, Android ranks this
    // app as bound to the app on screen (and it isn't frozen); in another app that rank drops. Gone for 5 s (or, should
    // that ever mislead, no ask from Projectivy for two of its intervals) means another app: the remote is told "not on
    // the home screen" once, and checking pauses (the screen is still looked at every 3 s, no network) until the
    // rank comes back or Projectivy asks again.
    private static boolean serviceHeld;
    private static volatile boolean away;
    private static long notOnTopSince, upAt;

    static boolean away() { return away; }

    static void serviceUp(Context c) {
        boolean held, was;
        synchronized (loop) {
            was = away;
            away = false;
            notOnTopSince = 0;
            upAt = System.currentTimeMillis();
            held = serviceHeld;
            serviceHeld = true;
            if (was || !held) { poke = true; pokedAt = System.currentTimeMillis(); loop.notifyAll(); }   // news for the remote
        }
        if (was || !held) Log.i(ListStore.TAG, "home screen: showing");
        if (!held) hold(c);
    }

    private static int lastImportance;
    private static boolean onTop() {
        ActivityManager.RunningAppProcessInfo me = new ActivityManager.RunningAppProcessInfo();
        ActivityManager.getMyMemoryState(me);
        if (me.importance != lastImportance) { lastImportance = me.importance; Log.d(ListStore.TAG, "importance " + me.importance); }
        return me.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE;
    }

    // Another app has been on screen for a while (checked each round of the loop).
    private static boolean leftHomeScreen(Context c) {
        long now = System.currentTimeMillis();
        if (onTop()) notOnTopSince = 0;
        else if (notOnTopSince == 0) notOnTopSince = now;
        // Projectivy's last ask, or this start (an ask from before Android ended the app says nothing about now)
        long lastAsk = Math.max(upAt, ListStore.prefs(c).getLong("asked_at", 0));
        boolean quiet = now - lastAsk > 2 * Math.max(60_000, ShuffleService.base(c)) + 30_000;
        return (notOnTopSince > 0 && now - notOnTopSince >= 5_000) || quiet;
    }

    /** Check in now (a change to send, a new wallpaper, a command to answer). */
    static void kick(Context c) {
        synchronized (loop) { poke = true; pokedAt = System.currentTimeMillis(); loop.notifyAll(); }
    }
    private static long lastCheck, pokedAt, interval = 10_000;

    static void statusChanged(Context c) { kick(c); }

    private static void run(Context c) {
        PowerManager pm = (PowerManager) c.getSystemService(Context.POWER_SERVICE);
        while (true) {
            long wait;
            synchronized (loop) {
                if (users == 0) { thread = null; return; }
                poke = false;
            }
            boolean changed = false, due;
            synchronized (loop) {
                if (serviceHeld && !away && leftHomeScreen(c)) { away = true; changed = true; Log.i(ListStore.TAG, "home screen: another app"); }
                else if (away && onTop()) { away = false; notOnTopSince = 0; changed = true; Log.i(ListStore.TAG, "home screen: showing"); }
                due = changed || pokedAt >= lastCheck || (!away && System.currentTimeMillis() - lastCheck >= interval);
            }
            if (due) {
                lastCheck = System.currentTimeMillis();
                if (paired(c) && (pm == null || pm.isInteractive())) {
                    try { checkIn(c); reachable = true; }
                    catch (Exception e) { reachable = false; Log.w(ListStore.TAG, "sync: " + e.getMessage()); }
                    interval = !reachable ? 60_000 : live ? 1_500 : 10_000;   // no connection: once a minute, even with a remote open
                } else {
                    interval = 60_000;
                }
            }
            // the next check-in is due after `interval`; meanwhile the screen is looked at every 2 s (3 s in another app)
            wait = away ? 3_000 : Math.max(200, Math.min(lastCheck + interval - System.currentTimeMillis(), serviceHeld ? 2_000 : Long.MAX_VALUE));
            if (pm != null && !pm.isInteractive()) wait = 60_000;
            synchronized (loop) {
                long until = System.currentTimeMillis() + wait;
                while (!poke && users > 0) {
                    long left = until - System.currentTimeMillis();
                    if (left <= 0) break;
                    try { loop.wait(left); } catch (InterruptedException e) { return; }
                }
            }
        }
    }

    private static void checkIn(Context c) throws Exception {
        SharedPreferences p = ListStore.prefs(c);
        if (p.getBoolean("settings_dirty", false)) {
            // only what changed here since the service last had it, so a change made on the PC or the remote
            // meanwhile isn't overwritten with this TV's older value
            int gen = p.getInt("settings_gen", 0);
            TvSettings now = settings(c);
            String was = p.getString("settings_synced", "");
            List<String> changed = TvSettings.changes(now, was.isEmpty() ? null : fromJson(new JSONObject(was)).clean());
            JSONObject full = toJson(now), patch = changed == null ? full : new JSONObject();
            if (changed != null) for (String k : changed) {
                if (!k.startsWith("filters.")) { patch.put(k, full.get(k)); continue; }
                String f = k.substring(8);
                if (!patch.has("filters")) patch.put("filters", new JSONObject());
                patch.getJSONObject("filters").put(f, full.getJSONObject("filters").get(f));
            }
            if (patch.length() > 0) {
                JSONObject o = new JSONObject().put("op", "settings").put("device", p.getString("sync_id", "")).put("patch", patch);
                call(c, "op", new JSONObject().put("ops", new JSONArray().put(o)), true);
            }
            synchronized (Sync.class) {   // a change saved during the call still waits to go up
                SharedPreferences.Editor e = p.edit().putString("settings_synced", full.toString()).putInt("doc_v", -1);   // read the doc back
                if (p.getInt("settings_gen", 0) == gen) e.putBoolean("settings_dirty", false);
                e.apply();
            }
        }
        JSONObject body = new JSONObject().put("v", p.getInt("doc_v", -1)).put("cs", p.getInt("cmd_seq", 0));
        JSONObject st = ShuffleService.status(c);
        String hash = Integer.toHexString(st.toString().hashCode());
        boolean sendSt = !hash.equals(p.getString("st_hash", ""));
        // this TV's clock goes with it (not part of the hash), so the remote can count down on one clock
        if (sendSt) body.put("st", new JSONObject(st.toString()).put("t", System.currentTimeMillis()));
        JSONObject r = call(c, "poll", body, true);
        SharedPreferences.Editor e = p.edit();
        if (sendSt) e.putString("st_hash", hash);
        boolean wasLive = live;
        live = r.optBoolean("live");
        if (live != wasLive) Log.i(ListStore.TAG, live ? "remote open: checking every 1.5 s" : "remote closed: checking every 10 s");
        long now = r.optLong("now", System.currentTimeMillis());
        JSONObject d = r.optJSONObject("doc");
        if (d != null) { saveDoc(c, d); e.putInt("doc_v", r.optInt("v")); }
        e.putInt("cmd_seq", r.optInt("cs", p.getInt("cmd_seq", 0))).apply();
        if (d != null) afterDoc(c);
        JSONArray cmds = r.optJSONArray("cmds");
        if (cmds != null) for (int i = 0; i < cmds.length(); i++) command(c, cmds.optJSONObject(i), now);
    }

    // A new document: take this TV's settings from it (unless a change made here is still on its way up).
    private static void afterDoc(Context c) {
        JSONObject me = doc(c).optJSONObject("devices");
        me = me == null ? null : me.optJSONObject(ListStore.prefs(c).getString("sync_id", ""));
        if (me != null) {
            String name = me.optString("name");
            if (!name.isEmpty()) ListStore.prefs(c).edit().putString("sync_name", name).apply();
            JSONObject s = me.optJSONObject("settings");
            if (s != null && !ListStore.prefs(c).getBoolean("settings_dirty", false)) {
                TvSettings next = fromJson(s).clean();
                if (!toJson(next).toString().equals(toJson(settings(c)).toString())) saveSettings(c, next, false);
                ListStore.prefs(c).edit().putString("settings_synced", toJson(settings(c)).toString()).apply();
            }
        }
        // a playlist this TV shuffles may have changed, or a wallpaper may have been hidden
        ShuffleService.poolMayHaveChanged(c);
        notifyListeners();
    }

    private static void command(Context c, JSONObject cmd, long now) {
        if (cmd == null) return;
        Log.i(ListStore.TAG, cmd.optString("type") + " (remote, sent " + Math.max(0, (now - cmd.optLong("at", now)) / 1000) + " s ago)");
        ListStore.prefs(c).edit().putInt("ack_seq", Math.max(ListStore.prefs(c).getInt("ack_seq", 0), cmd.optInt("seq"))).apply();
        statusChanged(c);   // the remote hears it arrived (and when the change is expected) at once
        switch (cmd.optString("type")) {
            case "next": ShuffleService.skipWait(c); break;
            case "prev": ShuffleService.previous(c); break;
            case "show": { Shuffle.Item w = item(cmd.optJSONObject("item")); if (w != null) ShuffleService.show(c, w); break; }
            case "refresh": ListStore.refreshNow(c, null); if (settings(c).mostfavOn()) ListStore.refreshNow(c, ListStore.MOSTFAV, null); break;
            default: break;
        }
    }

    // ---- HTTP

    private static JSONObject call(Context c, String action, JSONObject body, boolean auth) throws Exception {
        SharedPreferences p = ListStore.prefs(c);
        String token = auth ? p.getString("sync_token", "") : null;
        if (auth && token.isEmpty()) throw new IllegalStateException("not paired");
        if (auth) {
            // the sign-in goes only to the address it was made with: a changed address signs this TV out (pair it again
            // there), so its key is never sent to another server. Pairings from before 1.24 take the address they use.
            String at = p.getString("sync_server", "");
            if (at.isEmpty()) p.edit().putString("sync_server", ListStore.server(c)).apply();
            else if (!at.equals(ListStore.server(c))) {
                p.edit().remove("sync_token").remove("sync_id").remove("sync_server").remove("settings_synced").putInt("doc_v", -1).apply();
                Log.i(ListStore.TAG, "service address changed: signed out (pair again)");
                notifyListeners();
                throw new IllegalStateException("The address changed: pair this TV again");
            }
        }
        return request(c, action, body, token);
    }

    private static JSONObject request(Context c, String action, JSONObject body, String token) throws Exception {
        String server = ListStore.server(c);
        if (server.isEmpty()) throw new IllegalStateException("Set the service address first");
        HttpURLConnection http = (HttpURLConnection) new URL(server + "/api/sync/" + action).openConnection();
        http.setConnectTimeout(10_000);
        http.setReadTimeout(15_000);
        http.setRequestMethod("POST");
        http.setDoOutput(true);
        http.setRequestProperty("Content-Type", "application/json");
        http.setRequestProperty("User-Agent", "WallhavenShuffle-Projectivy/" + VERSION);
        if (token != null) http.setRequestProperty("Authorization", "Bearer " + token);
        try {
            try (OutputStream out = http.getOutputStream()) { out.write(body.toString().getBytes(StandardCharsets.UTF_8)); }
            int code = http.getResponseCode();
            InputStream in = code < 400 ? http.getInputStream() : http.getErrorStream();
            String text = in == null ? "" : new String(readAll(in), StandardCharsets.UTF_8);
            JSONObject j;
            try { j = new JSONObject(text); } catch (Exception e) { j = new JSONObject(); }
            if (code == 401 && token != null) {
                // signed out from the remote: forget the token, keep working on our own
                ListStore.prefs(c).edit().remove("sync_token").remove("sync_id").putInt("doc_v", -1).apply();
                notifyListeners();
            }
            if (code >= 400) throw new IllegalStateException(j.optString("error", "the service answered " + code));
            return j;
        } finally {
            http.disconnect();
        }
    }

    private static byte[] readAll(InputStream in) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buf = new byte[16 * 1024];
        for (int n; (n = in.read(buf)) > 0; ) out.write(buf, 0, n);
        in.close();
        return out.toByteArray();
    }
}
