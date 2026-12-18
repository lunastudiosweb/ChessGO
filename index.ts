import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.1";
import { Chess } from "npm:chess.js@1.0.0";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function jsonResponse(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return jsonResponse({ error: "Method not allowed." }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !anonKey || !serviceRoleKey) {
    return jsonResponse({ error: "Server configuration is incomplete." }, 500);
  }

  const authorization = req.headers.get("Authorization");
  if (!authorization) return jsonResponse({ error: "You must be signed in." }, 401);

  const userClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: authorization } },
  });
  const { data: authData, error: authError } = await userClient.auth.getUser();
  const user = authData?.user;
  if (authError || !user) return jsonResponse({ error: "Your session is invalid. Please log in again." }, 401);

  let body: { game_id?: string; from?: string; to?: string; promotion?: string };
  try {
    body = await req.json();
  } catch {
    return jsonResponse({ error: "Invalid request body." }, 400);
  }

  const { game_id, from, to } = body;
  const promotion = body.promotion || "q";
  if (!game_id || typeof from !== "string" || typeof to !== "string" ||
      !/^[a-h][1-8]$/.test(from) || !/^[a-h][1-8]$/.test(to) ||
      !["q", "r", "b", "n"].includes(promotion)) {
    return jsonResponse({ error: "Invalid move details." }, 400);
  }

  // The service-role client is used only inside this server function. Never expose its key in the browser.
  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data: game, error: gameError } = await admin
    .from("games")
    .select("id,white_player,black_player,status,current_fen,moves")
    .eq("id", game_id)
    .maybeSingle();

  if (gameError) return jsonResponse({ error: "Could not load this game." }, 500);
  if (!game) return jsonResponse({ error: "Game not found." }, 404);
  if (game.status !== "active") return jsonResponse({ error: "This game is already finished." }, 409);

  const color = user.id === game.white_player ? "w" : user.id === game.black_player ? "b" : null;
  if (!color) return jsonResponse({ error: "You are not a player in this game." }, 403);

  let chess: InstanceType<typeof Chess>;
  try {
    chess = new Chess(game.current_fen);
  } catch {
    return jsonResponse({ error: "The saved game position is invalid." }, 500);
  }

  if (chess.turn() !== color) return jsonResponse({ error: "It is not your turn." }, 409);

  let move;
  try {
    move = chess.move({ from, to, promotion });
  } catch {
    return jsonResponse({ error: "That is not a legal chess move." }, 400);
  }
  if (!move) return jsonResponse({ error: "That is not a legal chess move." }, 400);

  const nextMoves = Array.isArray(game.moves) ? game.moves : [];
  nextMoves.push({
    color: move.color,
    from: move.from,
    to: move.to,
    san: move.san,
    piece: move.piece,
    promotion: move.promotion ?? null,
  });

  let status = "active";
  let result: string | null = null;
  if (chess.isGameOver()) {
    status = "completed";
    if (chess.isCheckmate()) result = chess.turn() === "w" ? "black_win" : "white_win";
    else result = "draw";
  }

  // Compare-and-swap prevents two requests from applying moves to the same old position.
  const { data: updated, error: updateError } = await admin
    .from("games")
    .update({
      current_fen: chess.fen(),
      moves: nextMoves,
      status,
      result,
      updated_at: new Date().toISOString(),
      finished_at: status === "completed" ? new Date().toISOString() : null,
    })
    .eq("id", game.id)
    .eq("current_fen", game.current_fen)
    .eq("status", "active")
    .select("id,status,result,current_fen,moves")
    .maybeSingle();

  if (updateError) return jsonResponse({ error: "Could not save the move. Please try again." }, 500);
  if (!updated) return jsonResponse({ error: "The game changed before your move was saved. Refreshing the board." }, 409);

  return jsonResponse({ ok: true, game: updated });
});
