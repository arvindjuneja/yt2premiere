import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { describeResult, isSignedIn, netscapeCookies, videoId, videoTitle, videoUrl } from "../lib.js";

const ID = "dQw4w9WgXcQ";

test("the manifest lets pages reach the app over plain http, and nothing else", () => {
  const read = (name) => readFileSync(new URL(`../${name}`, import.meta.url), "utf8");
  const manifest = JSON.parse(read("manifest.json"));
  const app = read("app.js").match(/const APP = "(http:\/\/127\.0\.0\.1:\d+)"/)[1];
  const csp = manifest.content_security_policy.extension_pages;
  // Firefox's default policy would turn the request into https, which the app doesn't speak.
  assert.doesNotMatch(csp, /upgrade-insecure-requests/);
  assert.match(csp, new RegExp(`connect-src ${app}(;|$)`));
  assert.deepEqual(manifest.host_permissions, ["http://127.0.0.1/*"]);
  assert.deepEqual(manifest.permissions.sort(), ["activeTab", "contextMenus", "storage"]);
});

test("finds the video in every kind of YouTube link", () => {
  for (const link of [
    `https://www.youtube.com/watch?v=${ID}`,
    `http://youtube.com/watch?v=${ID}`,
    `https://m.youtube.com/watch?app=desktop&v=${ID}&t=10s`,
    `https://music.youtube.com/watch?v=${ID}&list=RDAMVM`,
    `https://www.youtube.com/watch?v=${ID}&list=PL123&index=2#x`,
    `https://youtu.be/${ID}?si=abc`,
    `https://www.youtube.com/shorts/${ID}`,
    `https://www.youtube.com/live/${ID}?feature=share`,
    `https://www.youtube.com/embed/${ID}`,
    `https://www.youtube-nocookie.com/embed/${ID}?rel=0`,
  ]) assert.equal(videoId(link), ID, link);
});

test("rejects pages that are not a single video", () => {
  for (const link of [
    undefined, null, "", "not a url", "about:blank",
    "https://www.youtube.com/",
    "https://www.youtube.com/watch",
    "https://www.youtube.com/watch?v=short",
    "https://www.youtube.com/@channel",
    "https://www.youtube.com/playlist?list=PL123",
    "https://www.youtube.com/embed/videoseries?list=PL123",
    "https://www.youtube.com/embed/live_stream?channel=UC1",
    `https://youtube.com.evil.example/watch?v=${ID}`,
    `https://notyoutube.com/watch?v=${ID}`,
    `https://example.com/?u=https://youtu.be/${ID}`,
    `javascript:"https://youtu.be/${ID}"`,
  ]) assert.equal(videoId(link), null, String(link));
});

test("builds a plain watch link and a clean title", () => {
  assert.equal(videoUrl(ID), `https://www.youtube.com/watch?v=${ID}`);
  assert.equal(videoTitle("(3) Some - video - YouTube"), "Some - video");
  assert.equal(videoTitle("(99+) A"), "A");
  assert.equal(videoTitle(undefined), "");
});

const cookie = (over) => ({
  domain: ".youtube.com", hostOnly: false, path: "/", secure: true, httpOnly: false,
  session: false, expirationDate: 2000000000, name: "A", value: "1", ...over,
});
const rows = (cookies) => netscapeCookies(cookies, 1000).split("\n").slice(1, -1);

test("writes the Netscape cookie format", () => {
  assert.equal(netscapeCookies([cookie()], 1000),
    "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t2000000000\tA\t1\n");
  assert.deepEqual(rows([
    cookie({ httpOnly: true }),
    cookie({ secure: false, expirationDate: 2000000000.75 }),
    cookie({ session: true, expirationDate: undefined }),
    cookie({ domain: "www.youtube.com", hostOnly: true }),
    cookie({ domain: "youtube.com" }),
    cookie({ value: "" }),
  ]), [
    "#HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t2000000000\tA\t1",
    ".youtube.com\tTRUE\t/\tFALSE\t2000000000\tA\t1",
    ".youtube.com\tTRUE\t/\tTRUE\t0\tA\t1",
    "www.youtube.com\tFALSE\t/\tTRUE\t2000000000\tA\t1",
    ".youtube.com\tTRUE\t/\tTRUE\t2000000000\tA\t1",
    ".youtube.com\tTRUE\t/\tTRUE\t2000000000\tA\t",
  ]);
});

test("leaves out other sites, expired cookies and anything that would break a line", () => {
  assert.deepEqual(rows([
    cookie({ domain: ".google.com" }),
    cookie({ domain: ".notyoutube.com" }),
    cookie({ domain: "youtube.com.evil.example" }),
    cookie({ expirationDate: 999 }),
    cookie({ name: "" }),
    cookie({ value: "a\tb" }),
    cookie({ value: "a\n.youtube.com" }),
  ]), []);
});

test("recognises a signed-in session", () => {
  assert.equal(isSignedIn([cookie({ name: "LOGIN_INFO" }), cookie({ name: "SAPISID" })]), true);
  assert.equal(isSignedIn([cookie({ name: "VISITOR_INFO1_LIVE" })]), false);
  assert.equal(isSignedIn([cookie({ name: "LOGIN_INFO" }), cookie({ name: "SAPISID", domain: ".google.com" })]), false);
});

test("describes the app's answer", () => {
  assert.equal(describeResult({ added: 1, downloading: false }).text, "Added to the list.");
  assert.equal(describeResult({ added: 1, downloading: true }, { start: true }).kind, "success");
  assert.match(describeResult({ added: 1, downloading: false }, { start: true }).text, /not started/);
  assert.deepEqual(describeResult({ added: 0, downloading: true }), { kind: "info", text: "Already in the list." });
  assert.equal(describeResult({ added: 1 }, { signIn: "missing" }).kind, "warning");
  assert.equal(describeResult({ added: 1 }, { signIn: "sent", cookiesSaved: false }).kind, "warning");
});
