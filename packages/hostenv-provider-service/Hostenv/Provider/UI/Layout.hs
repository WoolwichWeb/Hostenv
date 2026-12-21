{-# LANGUAGE MultilineStrings #-}
{-# LANGUAGE OverloadedStrings #-}

module Hostenv.Provider.UI.Layout (page, adminPage) where

import Data.Text (Text)
import Lucid
import Lucid.Base (makeAttribute)

import Hostenv.Provider.Config (AppConfig, uiPath)

page :: AppConfig -> Text -> Html () -> Html ()
page _ title body = document mempty title (div_ [class_ "narrow"] body)

adminPage :: AppConfig -> Text -> Text -> Html () -> Html ()
adminPage cfg active = document navigation
  where
    navigation = do
      nav_ [makeAttribute "aria-label" "Main"] $ do
        item "/" "Projects"
        item "/deployments" "Deployments"
        item "/host-keys" "Servers"
        item "/repository-access" "Repository access"
      a_ [class_ "sign-out", href_ (uiPath cfg "/logout")] "Sign out"
    item :: Text -> Html () -> Html ()
    item route = a_ ([href_ (uiPath cfg route)] <> [makeAttribute "aria-current" "page" | route == active])

document :: Html () -> Text -> Html () -> Html ()
document navigation title body = do
  doctype_
  html_ [lang_ "en-GB"] $ do
    head_ $ do
      meta_ [charset_ "utf-8"]
      meta_ [name_ "viewport", content_ "width=device-width,initial-scale=1"]
      title_ (toHtml (title <> " · Hostenv"))
      style_ pageStyles
    body_ $ do
      a_ [class_ "skip", href_ "#content"] "Skip to content"
      header_ $ div_ [class_ "wrap top"] $ do
        div_ [class_ "brand"] $ do
          toHtmlRaw ("""
            <svg width="32" height="32" viewBox="0 0 32 32" aria-hidden="true">
              <rect fill="#005b62" width="32" height="32" rx="8"/>
              <path d="M8 7v18m16-18v18M8 16h16" fill="none" stroke="#fff" stroke-width="3.2"/>
            </svg>
            """ :: Text)
          "hostenv"
        navigation
      main_ [class_ "wrap", id_ "content", tabindex_ "-1"] body

pageStyles :: Text
pageStyles = """
  * { box-sizing:border-box }
  :root { font:106.25%/1.5 system-ui,sans-serif; color:#142f38; background:#f6f8f8;
          --ink:#142f38; --link:#005b62; --muted:#475f66; --line:#cedbdd;
          --page-width:68rem; --gutter:clamp(1rem,4vw,3rem); --inset:1.4rem; --section-gap:1.55rem }
  body,h1,h2,h3,p,dl,dd { margin:0 }
  body { overflow-wrap:anywhere }
  .wrap { width:min(var(--page-width), 100% - 2 * var(--gutter)); margin-inline:auto }
  .narrow { max-width:42rem; margin-inline:auto }
  header { background:white; border-bottom:1px solid var(--line) }
  .top,nav,.header,.row,.actions,.split,.brand,.state { display:flex; align-items:center; gap:1rem; flex-wrap:wrap }
  .brand { gap:.45rem; font-size:1.48rem; font-weight:800; letter-spacing:-.06em }
  .top { gap:3rem; min-height:4.7rem }
  nav { gap:1.5rem }
  nav a { display:inline-block; color:var(--muted); padding:1.6rem 0 1.38rem; text-decoration:none; margin-bottom:4px }
  nav a[aria-current] { color:var(--ink); margin-bottom:0; border-bottom:4px solid var(--link) }
  nav a:hover { text-decoration:underline }
  .sign-out { margin-left:auto; font-size:.94rem }
  a,button.link { color:var(--link); font-weight:620; text-decoration:underline; text-decoration-thickness:1px; text-underline-offset:.19em }
  a:hover,button.link:hover { text-decoration-thickness:2px }
  button,.btn { display:inline-block; font:inherit; max-width:100%; padding:.6rem .9rem; border:1px solid transparent;
                background:var(--link); border-radius:6px; color:white; font-weight:640; cursor:pointer;
                text-decoration:none; overflow-wrap:anywhere; white-space:normal; text-align:left }
  button:hover,.btn:hover { background:#003b41 }
  .btn.subtle { background:#e6eeee; color:var(--link) }
  .btn.subtle:hover { background:#d3e2e2 }
  button.link { background:transparent; padding:.5rem 0 }
  label { font-weight:600 }
  input,select,textarea { font:inherit; min-width:0; max-width:100%; color:var(--ink); background:white;
                          padding:.55rem .75rem; border:1px solid #75888d; border-radius:6px }
  input[type=checkbox] { margin:0 .45rem 0 0; padding:0 }
  :focus-visible { outline:3px solid #1747b5; outline-offset:4px }
  .sr,.skip:not(:focus) { position:absolute; width:1px; height:1px; overflow:hidden; clip-path:inset(50%) }
  .skip:focus { display:inline-block; margin:.8rem 4% }
  main { padding:2rem 0 4rem }
  h1 { font-size:clamp(1.7rem,4vw,2.23rem); letter-spacing:-.04em; line-height:1.13; margin-bottom:var(--section-gap) }
  .header { margin-bottom:var(--section-gap) }
  .header h1 { margin:0 }
  h2 { font-size:1.15rem; letter-spacing:-.016em }
  h3 { font-size:1rem }
  h2 + p,h3 + p,p + p { margin-top:.38rem }
  small,.note,.summary { font-size:.9rem; color:var(--muted) }
  p { max-width:63ch }
  .eyebrow { color:var(--muted); text-transform:uppercase; letter-spacing:.07em; font-size:.77rem; font-weight:740; margin-bottom:.75rem }
  .panel,.sheet,.card,.alert,.check-result { background:white; border:1px solid var(--line); border-radius:10px; margin-bottom:var(--section-gap) }
  .panel,.card,.alert,.check-result { max-width:none; padding:1.15rem var(--inset) }
  .card { display:flex; flex-direction:column; gap:.75rem; margin-top:1rem }
  .card > button { align-self:flex-start }
  .warning,.alert { border-color:#dccba8; border-left:5px solid #9e4a0b; background:#fffaf0 }
  .warning h2,.alert h2 { color:#713505 }
  .success,.check-result { border-left:5px solid #197151; background:#f6fffa }
  .state { gap:.55rem }
  .row,.split,.header { justify-content:space-between }
  .row { padding:.95rem 0; border-bottom:1px solid #d7dedd }
  .row:last-child { border:0; padding-bottom:.15rem }
  .row>div,.split>div { flex:1 1 25rem; min-width:0 }
  .row p,.split p { font-size:.94rem; margin-top:.18rem }
  .row a { font-size:.94rem }
  .sheet { overflow:clip }
  table { width:100%; border-collapse:collapse; text-align:left }
  th,td { padding:1.08rem var(--inset); vertical-align:top }
  thead th { background:#ecf1f2; font-size:.9rem; color:#365055; padding-block:.72rem }
  tbody tr { border-top:1px solid var(--line) }
  td { width:34% }
  .sites td,.sites td strong { font-weight:400 }
  td .note,td a { display:block; margin-top:.3rem; font-size:.9rem }
  details { margin-top:1rem }
  summary { font-weight:620; color:var(--link); cursor:pointer }
  details p { margin-top:.6rem }
  .actions { gap:.75rem 1rem; margin-top:1rem }
  .card > .actions { margin-top:0 }
  dl { margin:1.3rem 0 }
  dl div { display:grid; grid-template-columns:9rem 1fr; padding:.7rem 0; border-top:1px solid var(--line); gap:1rem }
  dl div:last-child { border-bottom:1px solid var(--line) }
  dt { font-weight:650 }
  code { font-size:.93em; white-space:normal; overflow-wrap:anywhere }
  pre { max-width:100%; overflow:auto; background:#f0f4f4; padding:1rem }
  .inset { background:#f0f4f4; border-radius:6px; padding:1rem }
  details + .inset,details + button,details + h2,summary + h2,p + form { margin-top:1rem }
  .after { padding-block:1.1rem; border-top:1px solid var(--line); margin-top:1.6rem }
  .after p { margin-top:.4rem }
  .sources { width:100% }
  .review-use { display:block; width:fit-content; margin-top:.3rem }
  #permissions .panel .inset { margin-top:1rem }
  #permissions .card label { font-weight:500 }
  #permissions .card > div + div { border-top:1px solid var(--line); padding-top:.75rem }
  .repository > form { display:flex; flex-wrap:wrap; gap:.5rem 1.1rem; align-items:center; margin-top:.85rem }
  .repository > form .note { margin:0; flex-basis:100% }
  .repository > form button.link { padding:.15rem 0 }
  .repository .check-warning { color:#8a4009 }
  .repository .branch + div:not(:empty),#check-details h3 { margin-top:.85rem }
  #check-details[open] { border-top:1px solid var(--line); padding-top:.75rem }
  @media(min-width:726px) {
    .repository.overview { display:grid; grid-template-columns:minmax(0,1fr) auto; column-gap:1rem }
    .repository.overview > :not(form) { grid-column:1 }
    .repository.overview > form { grid-area:1 / 2 / 4; margin:0; max-width:16rem; align-content:center }
    .repository.overview > details { grid-column:1/-1 }
  }
  .repository .check-result { margin:0; border:0; padding:0; background:none }
  .repository details { margin-top:.55rem }
  .repository summary,#permissions > form > details:not(.sources) > summary { font-size:.9rem; font-weight:500 }
  .repository .branch { max-width:none }
  .repository .branch code { font:inherit }
  .repository .check-result p { margin-top:.25rem }
  .repository .check-result:not(:first-child) { margin-top:1rem }
  .inventory .row { padding-block:.7rem }
  .inventory .row:last-child { padding-bottom:0 }
  .inventory .row h3 { font-weight:550 }
  .inventory .row p { color:var(--muted) }
  .repository .note { margin-top:.4rem }
  .attention .row details { margin-top:.45rem }
  .attention .row details summary { font-size:.9rem; font-weight:500 }

  .sources article { margin-block:.75rem }
  .sources .btn { font-size:.9rem }
  .repository ul { padding-left:1.3em }
  .repository li { margin:.35rem 0 }
  .footer { margin-top:1.5rem }
  @media(max-width:900px) {
    .top { display:grid; grid-template-columns:1fr auto; gap:0; padding-top:.7rem }
    .sign-out { grid-column:2; grid-row:1 }
    nav { grid-column:1/-1; gap:1.3rem; font-size:.96rem }
    nav a { padding:.7rem 0 .6rem }
    .row,.split { gap:.5rem }
  }
  @media(max-width:725px) {
    :root { font-size:100%; --inset:1rem; --section-gap:1rem }
    main { padding-top:1.35rem }
    nav { display:grid; grid-template-columns:1fr 1.35fr; gap:0 .65rem }
    nav a { width:fit-content; font-size:.95rem; padding:.54rem 0 .41rem }
    table,tbody,tr,td,th { display:block }
    thead { position:absolute; clip-path:inset(50%); width:1px; height:1px; overflow:hidden }
    th,td { width:auto; padding:.5rem var(--inset) }
    tbody th { font-size:1.13rem; padding-top:1rem }
    td:last-child { padding-bottom:1rem }
    td:before { content:attr(data-label); font-size:.88rem; color:var(--muted); font-weight:600; display:block }
    dl div { grid-template-columns:1fr; gap:.25rem }
    .actions { gap:.45rem 1rem }
  }
  """
