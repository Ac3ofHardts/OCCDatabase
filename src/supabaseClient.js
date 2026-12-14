import { createClient } from "@supabase/supabase-js";

// When REACT_APP_SUPABASE_URL is empty, the API is served from the same origin
// as the app (self-hosted stack in deploy/, with Caddy routing /auth, /rest and
// /storage). That way one build works on any hostname or IP.
const supabaseUrl = process.env.REACT_APP_SUPABASE_URL || window.location.origin;
const supabaseAnonKey = process.env.REACT_APP_SUPABASE_ANON_KEY;

if (!supabaseAnonKey) {
  throw new Error('Missing REACT_APP_SUPABASE_ANON_KEY environment variable');
}

export const supabase = createClient(supabaseUrl, supabaseAnonKey, {
  auth: {
    persistSession: true,   
    autoRefreshToken: true,
  },
});