CHESSGO — STARTER WEBSITE
=========================

WHAT'S INCLUDED
---------------
- index.html: responsive ChessGO website and browser app.
- supabase.sql: database tables, profiles, matchmaking, leaderboard data, RLS and rating updates.
- supabase/functions/submit-move/index.ts: server-side legal-move validation using chess.js.

IMPORTANT
---------
This is a functional starter/MVP, not a finished Chess.com replacement. It includes email/password accounts,
casual and ranked matchmaking, live game updates, legal chess moves, game completion detection, profiles,
and a rating leaderboard. It does not yet include game clocks, resign/draw offers, chat, tournaments,
puzzles, friends, anti-cheat analysis, or mobile apps. The selected time control is currently a matchmaking
pool label; actual countdown clocks are not implemented yet.

1. CREATE A SUPABASE PROJECT
----------------------------
Create a project in Supabase. Open Project Settings -> API and copy:
- Project URL
- anon / publishable key

Do NOT use the service_role key in index.html.

2. RUN THE SQL
--------------
In the Supabase dashboard, open SQL Editor -> New query.
Open supabase.sql, copy all of it, paste it into the editor, and run it.

3. ADD YOUR SUPABASE KEYS TO THE WEBSITE
----------------------------------------
Open index.html in a code editor. Near the bottom, find:

const SUPABASE_URL = 'YOUR_SUPABASE_URL';
const SUPABASE_ANON_KEY = 'YOUR_SUPABASE_ANON_KEY';

Replace the placeholders with your project's URL and anon/publishable key.
The anon/publishable key is designed for browser use when Row Level Security is enabled.
Never paste the service_role key into the website.

4. DEPLOY THE MOVE VALIDATOR EDGE FUNCTION
------------------------------------------
Install the Supabase CLI and sign in, then from the ChessGO folder run:

  supabase login
  supabase link --project-ref YOUR_PROJECT_REF
  supabase functions deploy submit-move

The function uses these server-side environment variables:
- SUPABASE_URL
- SUPABASE_ANON_KEY
- SUPABASE_SERVICE_ROLE_KEY

Supabase normally provides the project URL and API keys to Edge Functions. If your function environment
does not have SUPABASE_SERVICE_ROLE_KEY, add it as a server-side Edge Function secret in your project.
Never add that key to index.html or commit it to a public repository.

5. RUN THE WEBSITE
------------------
For a quick local preview, open index.html in a modern browser. For deployment, upload index.html to a static
host (for example, Netlify, Cloudflare Pages, or GitHub Pages). Because this uses browser ES modules, use an
HTTP/HTTPS host rather than a file:// URL if your browser blocks module imports.

6. TEST IT
----------
- Create two test accounts using two separate browser profiles or devices.
- Open ChessGO in both and choose the same mode and time control.
- Click Find a match on each account.
- Make moves in turn. The Edge Function checks legal moves and whose turn it is.
- Complete a ranked game to test the rating and leaderboard updates.

NOTES
-----
- Email confirmation may be enabled in Supabase Auth. Confirm the signup email before logging in if required.
- Profiles are publicly readable for the leaderboard; email addresses are not stored in the public profiles table.
- This first version uses a simple Elo K=32 rating update.
- This starter does not implement authoritative chess clocks. Don't advertise the time-control labels as timed
  competitive games until clock handling and timeout adjudication are added.
- The Edge Function validates moves server-side. The service-role key stays server-side only.
