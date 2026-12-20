import{i as e}from"./rolldown-runtime-9C0vUP4u.js";import{Kz as t,MB as n,QU as r,RO as i,VO as a,bB as o,iW as s,jB as c,jo as l,rW as u}from"./ownerWindow-CxRZkrUE.js";import{Bu as d,Hu as f,Uu as p,Vu as m}from"./PierreEntryIcon-M6vh4CCA.js";import{t as h}from"./observeResize-DhKZDHod.js";import{n as g,r as _,t as v}from"./useResizableWidth-FOVWGY2m.js";var y=`file-tree-container`,b=`data-file-tree-style`,x=`data-file-tree-unsafe-css`,S=`data-file-tree-scrollbar-measure`,C=`data-file-tree-scrollbar-gutter-measured`,w=`--trees-scrollbar-gutter-measured`,ee=`header`,T=`context-menu`,E=`context-menu-trigger`,D=e(u(),1),O=e(s(),1),k=typeof window>`u`?D.useEffect:D.useLayoutEffect;function te(e,t,n){let r=e==null?null:(0,O.jsx)(`div`,{slot:ee,children:e}),i=t!=null&&n!=null?(0,O.jsx)(`div`,{slot:T,children:t(n.item,n.context)}):null;return r==null&&i==null?null:(0,O.jsxs)(O.Fragment,{children:[r,i]})}function A(e,t){return typeof window>`u`&&t!=null?(0,O.jsxs)(O.Fragment,{children:[(0,O.jsx)(`template`,{shadowrootmode:`open`,dangerouslySetInnerHTML:{__html:t.shadowHtml}}),e]}):(0,O.jsx)(O.Fragment,{children:e})}function ne(e){let t=e.shadowRoot;return t?.querySelector(`[data-file-tree-id]`)instanceof HTMLElement||t?.querySelector(`[data-file-tree-id]`)instanceof SVGElement||e.querySelector(`template[shadowrootmode="open"]`)instanceof HTMLTemplateElement}function re(e,t,n,r,i){let a={...e??{}};if(t!=null&&delete a.header,n){let t=e?.contextMenu,n=t?.onClose,o=t?.onOpen;a.contextMenu={...t??{},enabled:!0,onClose:()=>{n?.(),r()},onOpen:(e,t)=>{i(e,t),o?.(e,t)}},delete a.contextMenu.render}return a.header!=null||a.contextMenu!=null?a:void 0}function j(e){let t=(0,D.useRef)(e.getComposition()),n=(0,D.useRef)(e);return n.current!==e&&(n.current=e,t.current=e.getComposition()),t.current}function ie({header:e,id:t,model:n,preloadedData:r,renderContextMenu:i,...a}){let[o,s]=(0,D.useState)(null),[c,l]=(0,D.useState)(null),u=j(n),d=i!=null,[f,p]=(0,D.useState)(d);f!==d&&(p(d),o!=null&&s(null));let m=(0,D.useCallback)(()=>{s(null)},[]),h=(0,D.useCallback)((e,t)=>{s({context:t,item:e})},[]),g=(0,D.useMemo)(()=>re(u,e,d,m,h),[u,m,h,d,e]),_=(0,D.useCallback)(e=>{l(e)},[]);k(()=>{n.setComposition(g)},[g,n]),k(()=>{if(c!=null)return r!=null&&ne(c)?n.hydrate({fileTreeContainer:c}):n.render({fileTreeContainer:c}),()=>{n.unmount(),n.setComposition(u)}},[u,c,n,r]);let v=A(te(e,i,o),r),b=t??r?.id,x={"--trees-item-height":`${String(n.getItemHeight())}px`,"--trees-density-override":n.getDensityFactor(),...a.style};return(0,O.jsx)(y,{...a,id:b,ref:_,style:x,suppressHydrationWarning:r!=null,children:v})}var ae=Object.freeze({searchPlaceholder:`Search…`,contextMenuTrigger:`Options`,renameItem:e=>`Rename ${e}`,gitStatusTitles:Object.freeze({added:`Git status: added`,deleted:`Git status: deleted`,ignored:`Git status: ignored`,modified:`Git status: modified`,renamed:`Git status: renamed`,untracked:`Git status: untracked`}),containsGitStatusTitle:`Contains git status items`});function oe(e){if(e==null)return ae;let t=ae,n=e.gitStatusTitles;return{searchPlaceholder:e.searchPlaceholder??t.searchPlaceholder,contextMenuTrigger:e.contextMenuTrigger??t.contextMenuTrigger,renameItem:e.renameItem??t.renameItem,gitStatusTitles:n==null?t.gitStatusTitles:{added:n.added??t.gitStatusTitles.added,deleted:n.deleted??t.gitStatusTitles.deleted,ignored:n.ignored??t.gitStatusTitles.ignored,modified:n.modified??t.gitStatusTitles.modified,renamed:n.renamed??t.gitStatusTitles.renamed,untracked:n.untracked??t.gitStatusTitles.untracked},containsGitStatusTitle:e.containsGitStatusTitle??t.containsGitStatusTitle}}var se={compact:{itemHeight:24,factor:.8},default:{itemHeight:30,factor:1},relaxed:{itemHeight:36,factor:1.2}};function ce(e,t){if(typeof e==`number`)return{itemHeight:t??se.default.itemHeight,factor:e};let n=se[e??`default`];return{itemHeight:t??n.itemHeight,factor:n.factor}}var le=se.default.itemHeight,ue=`@layer base {
  :host {
    --trees-accent: var(--trees-accent-override, #009fff);
    --trees-fg: var(--trees-fg-override, var(--trees-theme-sidebar-fg, light-dark(#6c6c71, #adadb1)));
    --trees-fg-muted: var(--trees-fg-muted-override, var(--trees-theme-sidebar-header-fg, #84848a));
    --trees-bg: var(--trees-bg-override, var(--trees-theme-sidebar-bg, light-dark(#f8f8f8, #141415)));
    --trees-bg-muted: var(--trees-bg-muted-override, var(--trees-theme-list-hover-bg, light-dark(color-mix(in lab,
            var(--trees-accent) var(--trees-bg-alpha-light, 8%),
            var(--trees-bg)), color-mix(in lab,
            var(--trees-accent) var(--trees-bg-alpha-dark, 10%),
            var(--trees-bg)))));
    --trees-input-bg: var(--trees-input-bg-override, light-dark(#f8f8f8, #070707));
    --trees-added-light: #16a994;
    --trees-added-dark: #00cab1;
    --trees-ignored-light: #adadb1;
    --trees-ignored-dark: #4a4a4e;
    --trees-modified-light: #1ca1c7;
    --trees-modified-dark: #08c0ef;
    --trees-renamed-light: #d5a910;
    --trees-renamed-dark: #ffd452;
    --trees-untracked-light: #16a994;
    --trees-untracked-dark: #00cab1;
    --trees-deleted-light: #ff2e3f;
    --trees-deleted-dark: #ff6762;
    --trees-border-color: var(--trees-border-color-override, var(--trees-theme-sidebar-border, light-dark(#eeeeef, #070707)));
    --trees-indent-guide-bg: var(--trees-indent-guide-bg-override, color-mix(in lab, var(--trees-fg-muted) 25%, transparent));
    --trees-density: var(--trees-density-override, 1);
    --trees-border-radius: var(--trees-border-radius-override, calc(6px * var(--trees-density)));
    --trees-font-family: var(--trees-font-family-override, system-ui);
    --trees-font-size: var(--trees-font-size-override, 13px);
    --trees-font-weight-regular: var(--trees-font-weight-regular-override, 400);
    --trees-font-weight-semibold: var(--trees-font-weight-semibold-override, 600);
    --trees-focus-ring-color: var(--trees-focus-ring-color-override, var(--trees-theme-focus-ring, var(--trees-accent)));
    --trees-focus-ring-width: var(--trees-focus-ring-width-override, 1px);
    --trees-focus-ring-offset: var(--trees-focus-ring-offset-override, -1px);
    --trees-search-fg: var(--trees-search-fg-override, var(--trees-theme-input-fg, var(--trees-fg)));
    --trees-search-font-weight: var(--trees-search-font-weight-override, 600);
    --trees-search-bg: var(--trees-search-bg-override, var(--trees-theme-input-bg, var(--trees-input-bg)));
    --trees-scrollbar-thumb: var(--trees-scrollbar-thumb-override, var(--trees-theme-scrollbar-thumb, color-mix(in lab, var(--trees-fg) 25%, var(--trees-bg))));
    --trees-selected-fg: var(--trees-selected-fg-override, var(--trees-theme-list-active-selection-fg, var(--trees-fg)));
    --trees-selected-bg: var(--trees-selected-bg-override, var(--trees-theme-list-active-selection-bg, light-dark(color-mix(in lab, var(--trees-accent) 12%, var(--trees-bg)), color-mix(in lab, var(--trees-accent) 15%, var(--trees-bg)))));
    --trees-selected-focused-border-color: var(--trees-selected-focused-border-color-override, var(--trees-theme-focus-ring, var(--trees-accent)));
    --trees-status-added: var(--trees-status-added-override, var(--trees-theme-git-added-fg, light-dark(var(--trees-added-light), var(--trees-added-dark))));
    --trees-status-ignored: var(--trees-status-ignored-override, var(--trees-theme-git-ignored-fg, light-dark(var(--trees-ignored-light), var(--trees-ignored-dark))));
    --trees-status-modified: var(--trees-status-modified-override, var(--trees-theme-git-modified-fg, light-dark(var(--trees-modified-light), var(--trees-modified-dark))));
    --trees-status-renamed: var(--trees-status-renamed-override, var(--trees-theme-git-renamed-fg, light-dark(var(--trees-renamed-light), var(--trees-renamed-dark))));
    --trees-status-untracked: var(--trees-status-untracked-override, var(--trees-theme-git-untracked-fg, light-dark(var(--trees-untracked-light), var(--trees-untracked-dark))));
    --trees-status-deleted: var(--trees-status-deleted-override, var(--trees-theme-git-deleted-fg, light-dark(var(--trees-deleted-light), var(--trees-deleted-dark))));
    --trees-git-modified-color: var(--trees-git-modified-color-override, var(--trees-status-modified));
    --trees-git-added-color: var(--trees-git-added-color-override, var(--trees-status-added));
    --trees-git-ignored-color: var(--trees-git-ignored-color-override, var(--trees-status-ignored));
    --trees-git-deleted-color: var(--trees-git-deleted-color-override, var(--trees-status-deleted));
    --trees-git-renamed-color: var(--trees-git-renamed-color-override, var(--trees-status-renamed));
    --trees-git-untracked-color: var(--trees-git-untracked-color-override, var(--trees-status-untracked));
    --trees-icon-gray: light-dark(#84848a, #adadb1);
    --trees-icon-red: light-dark(#d52c36, #ff6762);
    --trees-icon-vermilion: light-dark(#ff8c5b, #d5512f);
    --trees-icon-orange: light-dark(#d47628, #ffa359);
    --trees-icon-yellow: light-dark(#d5a910, #ffd452);
    --trees-icon-green: light-dark(#199f43, #5ecc71);
    --trees-icon-teal: light-dark(#17a5af, #64d1db);
    --trees-icon-cyan: light-dark(#1ca1c7, #68cdf2);
    --trees-icon-blue: light-dark(#1a85d4, #69b1ff);
    --trees-icon-indigo: light-dark(#693acf, #9d6afb);
    --trees-icon-purple: light-dark(#a631be, #d568ea);
    --trees-icon-pink: light-dark(#d32a61, #ff678d);
    --trees-icon-mauve: light-dark(#594c5b, #79697b);
    --trees-file-icon-color-default: var(--trees-file-icon-color, var(--trees-icon-gray));
    --trees-file-icon-color-astro: var(--trees-file-icon-color, var(--trees-icon-purple));
    --trees-file-icon-color-babel: var(--trees-file-icon-color, var(--trees-icon-yellow));
    --trees-file-icon-color-bash: var(--trees-file-icon-color, var(--trees-icon-green));
    --trees-file-icon-color-biome: var(--trees-file-icon-color, var(--trees-icon-blue));
    --trees-file-icon-color-bootstrap: var(--trees-file-icon-color, var(--trees-icon-indigo));
    --trees-file-icon-color-browserslist: var(--trees-file-icon-color, var(--trees-icon-yellow));
    --trees-file-icon-color-bun: var(--trees-file-icon-color, var(--trees-icon-mauve));
    --trees-file-icon-color-c: var(--trees-file-icon-color, var(--trees-icon-blue));
    --trees-file-icon-color-cpp: var(--trees-file-icon-color, var(--trees-icon-blue));
    --trees-file-icon-color-claude: var(--trees-file-icon-color, var(--trees-icon-orange));
    --trees-file-icon-color-css: var(--trees-file-icon-color, var(--trees-icon-indigo));
    --trees-file-icon-color-database: var(--trees-file-icon-color, var(--trees-icon-purple));
    --trees-file-icon-color-docker: var(--trees-file-icon-color, var(--trees-icon-blue));
    --trees-file-icon-color-eslint: var(--trees-file-icon-color, var(--trees-icon-indigo));
    --trees-file-icon-color-git: var(--trees-file-icon-vermilion, var(--trees-icon-vermilion));
    --trees-file-icon-color-go: var(--trees-file-icon-color, var(--trees-icon-cyan));
    --trees-file-icon-color-graphql: var(--trees-file-icon-color, var(--trees-icon-pink));
    --trees-file-icon-color-html: var(--trees-file-icon-color, var(--trees-icon-orange));
    --trees-file-icon-color-image: var(--trees-file-icon-color, var(--trees-icon-pink));
    --trees-file-icon-color-javascript: var(--trees-file-icon-color, var(--trees-icon-yellow));
    --trees-file-icon-color-json: var(--trees-file-icon-color, var(--trees-icon-orange));
    --trees-file-icon-color-markdown: var(--trees-file-icon-color, var(--trees-icon-green));
    --trees-file-icon-color-mcp: var(--trees-file-icon-color, var(--trees-icon-teal));
    --trees-file-icon-color-npm: var(--trees-file-icon-color, var(--trees-icon-red));
    --trees-file-icon-color-oxc: var(--trees-file-icon-cyan, var(--trees-icon-cyan));
    --trees-file-icon-color-postcss: var(--trees-file-icon-color, var(--trees-icon-red));
    --trees-file-icon-color-prettier: var(--trees-file-icon-color, var(--trees-icon-teal));
    --trees-file-icon-color-python: var(--trees-file-icon-color, var(--trees-icon-blue));
    --trees-file-icon-color-react: var(--trees-file-icon-color, var(--trees-icon-cyan));
    --trees-file-icon-color-ruby: var(--trees-file-icon-color, var(--trees-icon-red));
    --trees-file-icon-color-rust: var(--trees-file-icon-color, var(--trees-icon-orange));
    --trees-file-icon-color-sass: var(--trees-file-icon-color, var(--trees-icon-pink));
    --trees-file-icon-color-svg: var(--trees-file-icon-color, var(--trees-icon-orange));
    --trees-file-icon-color-svelte: var(--trees-file-icon-color, var(--trees-icon-red));
    --trees-file-icon-color-svgo: var(--trees-file-icon-color, var(--trees-icon-green));
    --trees-file-icon-color-swift: var(--trees-file-icon-color, var(--trees-icon-orange));
    --trees-file-icon-color-table: var(--trees-file-icon-color, var(--trees-icon-teal));
    --trees-file-icon-color-text: var(--trees-file-icon-color, var(--trees-icon-gray));
    --trees-file-icon-color-tailwind: var(--trees-file-icon-color, var(--trees-icon-cyan));
    --trees-file-icon-color-terraform: var(--trees-file-icon-color, var(--trees-icon-indigo));
    --trees-file-icon-color-typescript: var(--trees-file-icon-color, var(--trees-icon-blue));
    --trees-file-icon-color-vite: var(--trees-file-icon-color, var(--trees-icon-purple));
    --trees-file-icon-color-vscode: var(--trees-file-icon-color, var(--trees-icon-blue));
    --trees-file-icon-color-vue: var(--trees-file-icon-color, var(--trees-icon-green));
    --trees-file-icon-color-wasm: var(--trees-file-icon-color, var(--trees-icon-indigo));
    --trees-file-icon-color-webpack: var(--trees-file-icon-color, var(--trees-icon-blue));
    --trees-file-icon-color-yml: var(--trees-file-icon-color, var(--trees-icon-red));
    --trees-file-icon-color-zig: var(--trees-file-icon-color, var(--trees-icon-orange));
    --trees-file-icon-color-zip: var(--trees-file-icon-color, var(--trees-icon-orange));
    --trees-level-gap: var(--trees-level-gap-override, calc(8px * var(--trees-density)));
    --trees-item-padding-x: var(--trees-item-padding-x-override, calc(8px * var(--trees-density)));
    --trees-item-margin-x: var(--trees-item-margin-x-override, calc(2px * var(--trees-density)));
    --trees-item-row-gap: var(--trees-item-row-gap-override, calc(6px * var(--trees-density)));
    --trees-icon-width: var(--trees-icon-width-override, 16px);
    --trees-icon-nudge: var(--trees-icon-nudge-override, calc(1px * var(--trees-density)));
    --trees-row-height: var(--trees-item-height, 30px);
    --trees-git-lane-width: var(--trees-git-lane-width-override, 12px);
    --trees-action-lane-width: var(--trees-action-lane-width-override, calc(var(--trees-icon-width) + 2px));
    --trees-context-menu-trigger-inline-offset: calc(var(--trees-padding-inline) + var(--trees-item-padding-x) -
        var(--trees-focus-ring-width));
    --trees-scrollbar-gutter: var(--trees-scrollbar-gutter-override, 6px);
    --trees-padding-inline: var(--trees-padding-inline-override, 16px);
    color-scheme: light dark;
    font-size: var(--trees-font-size);
    color: var(--trees-fg);
    background-color: var(--trees-bg);
    --truncate-marker-background-color: var(--trees-bg);
    --truncate-marker-background-overlay-color: transparent;
    font-family: var(--trees-font-family);
    font-weight: var(--trees-font-weight-regular);
    flex-direction: column;
    display: flex;
  }

  :host([data-file-tree-virtualized="true"]) {
    height: 100%;
    overflow: hidden;
  }

  [data-file-tree-virtualized-wrapper="true"], [data-file-tree-virtualized-root="true"] {
    flex-direction: column;
    height: 100%;
    display: flex;
    overflow: hidden;
  }

  [data-file-tree-virtualized-scroll="true"], [data-file-tree-scrollbar-measure="true"] {
    --trees-scrollbar-thumb-current: transparent;
    scrollbar-gutter: stable;
    overflow-y: auto;

    &:hover {
      --trees-scrollbar-thumb-current: var(--trees-scrollbar-thumb);
    }

    &::-webkit-scrollbar {
      width: var(--trees-scrollbar-gutter);
      height: var(--trees-scrollbar-gutter);
    }

    &::-webkit-scrollbar-track {
      background: none;
    }

    &::-webkit-scrollbar-thumb {
      background-color: var(--trees-scrollbar-thumb-current);
      border-radius: calc(var(--trees-scrollbar-gutter) / 2);
      background-clip: content-box;
      border: 1px solid #0000;
    }

    &::-webkit-scrollbar-corner {
      background-color: #0000;
    }
  }

  [data-file-tree-scrollbar-measure="true"] {
    visibility: hidden;
    pointer-events: none;
    width: 100px;
    height: 100px;
    position: absolute;
    top: 0;
    left: 0;
  }

  @supports ((-moz-appearance: none)) {
    [data-file-tree-virtualized-scroll="true"], [data-file-tree-scrollbar-measure="true"] {
      scrollbar-width: thin;
      scrollbar-color: var(--trees-scrollbar-thumb-current) transparent;
    }
  }

  [data-file-tree-virtualized-scroll="true"] {
    min-height: 0;
    padding-inline: max(calc(var(--trees-padding-inline) - var(--trees-item-margin-x)),
        0px)
      /* NOTE(amadeus): We can assume that all Webkit based browser gutters
       * will align to the value of '--trees-scrollbar-gutter', however if not, then
       * \`--trees-scrollbar-gutter-measured\` should correct it. Mostly we are
       * hoping to avoid SSR alignment jumps if possible. In non-SSR'd environments
       * \`--trees-scrollbar-gutter-measured\` should always be immediately available.
       */
      max(calc(var(--trees-padding-inline) - var(--trees-item-margin-x) -
            var(--trees-scrollbar-gutter-measured, var(--trees-scrollbar-gutter))),
        0px);
    flex: 1 1 0;
    position: relative;
    overflow-y: auto;
  }

  @supports ((-moz-appearance: none)) {
    [data-file-tree-virtualized-scroll="true"] {
      padding-inline: max(calc(var(--trees-padding-inline) - var(--trees-item-margin-x)),
          0px)
        /* NOTE(amadeus): However on Firefox it can vary a little bit, but most
         * likely the majority of cases will default to a 0px width scrollbar lets
         * inherit that first to avoid SSR jumps. In non-SSR'd environments
         * \`--trees-scrollbar-gutter-measured\` should always be immediately available.
         */
        max(calc(var(--trees-padding-inline) - var(--trees-item-margin-x) -
              var(--trees-scrollbar-gutter-measured, 0px)),
          0px);
    }
  }

  [data-file-tree-sticky-overlay="true"] {
    z-index: 4;
    pointer-events: none;
    height: 0;
    position: sticky;
    top: 0;
    overflow: visible;
  }

  [data-file-tree-virtualized-root="true"][data-scroll-at-top="true"]:not([data-overlay-reveal]) [data-file-tree-sticky-overlay="true"] {
    visibility: hidden;
  }

  [data-file-tree-sticky-overlay-content="true"] {
    background-color: var(--trees-bg);
    pointer-events: none;
    position: relative;
  }

  [data-file-tree-virtualized-list="true"] {
    background-color: var(--trees-bg);
    overflow-anchor: none;
    width: 100%;
    min-height: 100%;
    position: relative;

    &[data-is-scrolling] {
      pointer-events: none;
    }
  }

  [data-file-tree-virtualized-sticky-offset="true"] {
    contain: layout size;
  }

  [data-file-tree-virtualized-sticky="true"] {
    isolation: isolate;
    will-change: transform;
    flex-direction: column;
    width: 100%;
    display: flex;
    position: sticky;
    top: 0;
  }

  [data-file-tree-search-container] {
    padding: 0;
    padding-inline: var(--trees-padding-inline);
    margin-bottom: var(--trees-item-row-gap);
    display: flex;
  }

  [data-file-tree-search-input] {
    --trees-focus-ring-width: 2px;
    font-family: var(--trees-font-family);
    font-size: var(--trees-font-size);
    height: var(--trees-row-height);
    padding-inline: var(--trees-item-padding-x);
    line-height: var(--trees-row-height);
    color: var(--trees-search-fg);
    background-color: var(--trees-search-bg);
    border: 1px solid var(--trees-border-color);
    border-radius: var(--trees-border-radius);
    outline: none;
    flex: 1;
    margin-block: 1px;

    &::placeholder {
      color: color-mix(in lab,
        var(--trees-search-fg) 65%,
        var(--trees-search-bg));
    }

    &:focus-visible, &[data-file-tree-search-input-fake-focus="true"] {
      outline: var(--trees-focus-ring-width) solid var(--trees-focus-ring-color);
      outline-offset: var(--trees-focus-ring-offset);
    }
  }

  [role="tree"] {
    gap: var(--trees-gap-override, 0);
    flex-direction: column;
    display: flex;
    position: relative;
  }

  [data-type="item"] {
    color: inherit;
    font-family: var(--trees-font-family);
    font-size: var(--trees-font-size);
    text-align: start;
    background-color: var(--trees-bg);
    padding: 0 var(--trees-item-padding-x);
    margin: 0 var(--trees-item-margin-x);
    cursor: pointer;
    user-select: none;
    -webkit-touch-callout: none;
    touch-action: manipulation;
    flex: 0 0 var(--trees-row-height);
    height: var(--trees-row-height);
    line-height: var(--trees-row-height);
    align-items: center;
    gap: var(--trees-item-row-gap);
    border-radius: var(--trees-border-radius);
    --truncate-marker-background-color: var(--trees-bg);
    --truncate-marker-background-overlay-color: transparent;
    --truncate-marker-block-inset: 0px;
    border: none;
    outline: none;
    display: flex;
    position: relative;

    &:hover, &[data-item-context-hover="true"] {
      background-color: var(--trees-bg-muted);
      --truncate-marker-background-overlay-color: var(--trees-bg-muted);
    }

    &[data-item-focused="true"], &:focus-visible {
      z-index: 2;

      & [data-item-flattened-subitems] {
        --truncate-marker-block-inset: var(--trees-focus-ring-width);
      }

      &:before {
        content: "";
        border-radius: var(--trees-border-radius);
        outline: var(--trees-focus-ring-width) solid
          var(--trees-focus-ring-color);
        outline-offset: var(--trees-focus-ring-offset);
        pointer-events: none;
        display: block;
        position: absolute;
        inset: 0;
      }

      &[data-item-selected="true"]:before {
        outline-color: var(--trees-selected-focused-border-color);
      }
    }

    &[data-item-selected="true"] {
      color: var(--trees-selected-fg);
      background-color: var(--trees-selected-bg);
      --truncate-marker-background-overlay-color: var(--trees-selected-bg);
      z-index: 3;

      & [data-item-section="icon"] {
        color: var(--trees-selected-fg);
      }
    }

    &[data-item-search-match="true"] {
      font-weight: var(--trees-search-font-weight);
    }
  }

  [data-type="item"][data-file-tree-sticky-row="true"] {
    pointer-events: auto;
  }

  [data-file-tree-virtualized-root="true"][data-is-scrolling] [data-type="item"][data-file-tree-sticky-row="true"] {
    pointer-events: none;
  }

  [data-file-tree-virtualized-root="true"][data-is-scrolling] [data-type="item"][data-file-tree-sticky-row="true"]:hover:not([data-item-selected="true"]), [data-file-tree-virtualized-root="true"][data-is-scrolling] [data-type="item"][data-file-tree-sticky-row="true"][data-item-context-hover="true"]:not([data-item-selected="true"]) {
    background-color: var(--trees-bg);
    --truncate-marker-background-overlay-color: transparent;
  }

  [data-item-selected="true"]:has( + [data-item-selected="true"]) {
    border-bottom-right-radius: 0;
    border-bottom-left-radius: 0;
  }

  [data-item-selected="true"] + [data-item-selected="true"] {
    border-top-left-radius: 0;
    border-top-right-radius: 0;
  }

  [data-item-flattened-subitems] {
    align-items: center;
    gap: 2px;
    display: inline-flex;
  }

  [data-item-flattened-subitem]:hover, [data-item-flattened-subitem-drag-target="true"] {
    text-decoration: underline;
  }

  [data-item-section="icon"] {
    color: var(--trees-fg-muted);
    fill: currentColor;
    width: var(--trees-icon-width);
    flex-shrink: 0;
    justify-content: center;
    align-items: center;
    display: flex;
  }

  :where([data-item-section="icon"] > [data-icon-token]) {
    color: var(--trees-fg-muted);
  }

  [data-file-tree-colored-icons="true"] {
    & [data-icon-token="astro"] {
      color: var(--trees-file-icon-color-astro);
    }

    & [data-icon-token="babel"] {
      color: var(--trees-file-icon-color-babel);
    }

    & [data-icon-token="bash"] {
      color: var(--trees-file-icon-color-bash);
    }

    & [data-icon-token="biome"] {
      color: var(--trees-file-icon-color-biome);
    }

    & [data-icon-token="bootstrap"] {
      color: var(--trees-file-icon-color-bootstrap);
    }

    & [data-icon-token="browserslist"] {
      color: var(--trees-file-icon-color-browserslist);
    }

    & [data-icon-token="bun"] {
      color: var(--trees-file-icon-color-bun);
    }

    & [data-icon-token="c"] {
      color: var(--trees-file-icon-color-c);
    }

    & [data-icon-token="cpp"] {
      color: var(--trees-file-icon-color-cpp);
    }

    & [data-icon-token="claude"] {
      color: var(--trees-file-icon-color-claude);
    }

    & [data-icon-token="css"] {
      color: var(--trees-file-icon-color-css);
    }

    & [data-icon-token="database"] {
      color: var(--trees-file-icon-color-database);
    }

    & [data-icon-token="default"] {
      color: var(--trees-file-icon-color-default);
    }

    & [data-icon-token="docker"] {
      color: var(--trees-file-icon-color-docker);
    }

    & [data-icon-token="eslint"] {
      color: var(--trees-file-icon-color-eslint);
    }

    & [data-icon-token="git"] {
      color: var(--trees-file-icon-color-git);
    }

    & [data-icon-token="go"] {
      color: var(--trees-file-icon-color-go);
    }

    & [data-icon-token="graphql"] {
      color: var(--trees-file-icon-color-graphql);
    }

    & [data-icon-token="html"] {
      color: var(--trees-file-icon-color-html);
    }

    & [data-icon-token="image"] {
      color: var(--trees-file-icon-color-image);
    }

    & [data-icon-token="javascript"] {
      color: var(--trees-file-icon-color-javascript);
    }

    & [data-icon-token="json"] {
      color: var(--trees-file-icon-color-json);
    }

    & [data-icon-token="markdown"] {
      color: var(--trees-file-icon-color-markdown);
    }

    & [data-icon-token="mcp"] {
      color: var(--trees-file-icon-color-mcp);
    }

    & [data-icon-token="npm"] {
      color: var(--trees-file-icon-color-npm);
    }

    & [data-icon-token="oxc"] {
      color: var(--trees-file-icon-color-oxc);
    }

    & [data-icon-token="postcss"] {
      color: var(--trees-file-icon-color-postcss);
    }

    & [data-icon-token="prettier"] {
      color: var(--trees-file-icon-color-prettier);
    }

    & [data-icon-token="python"] {
      color: var(--trees-file-icon-color-python);
    }

    & [data-icon-token="react"] {
      color: var(--trees-file-icon-color-react);
    }

    & [data-icon-token="ruby"] {
      color: var(--trees-file-icon-color-ruby);
    }

    & [data-icon-token="rust"] {
      color: var(--trees-file-icon-color-rust);
    }

    & [data-icon-token="sass"] {
      color: var(--trees-file-icon-color-sass);
    }

    & [data-icon-token="svg"] {
      color: var(--trees-file-icon-color-svg);
    }

    & [data-icon-token="svelte"] {
      color: var(--trees-file-icon-color-svelte);
    }

    & [data-icon-token="svgo"] {
      color: var(--trees-file-icon-color-svgo);
    }

    & [data-icon-token="swift"] {
      color: var(--trees-file-icon-color-swift);
    }

    & [data-icon-token="table"] {
      color: var(--trees-file-icon-color-table);
    }

    & [data-icon-token="text"] {
      color: var(--trees-file-icon-color-text);
    }

    & [data-icon-token="tailwind"] {
      color: var(--trees-file-icon-color-tailwind);
    }

    & [data-icon-token="terraform"] {
      color: var(--trees-file-icon-color-terraform);
    }

    & [data-icon-token="typescript"] {
      color: var(--trees-file-icon-color-typescript);
    }

    & [data-icon-token="vite"] {
      color: var(--trees-file-icon-color-vite);
    }

    & [data-icon-token="vscode"] {
      color: var(--trees-file-icon-color-vscode);
    }

    & [data-icon-token="vue"] {
      color: var(--trees-file-icon-color-vue);
    }

    & [data-icon-token="wasm"] {
      color: var(--trees-file-icon-color-wasm);
    }

    & [data-icon-token="webpack"] {
      color: var(--trees-file-icon-color-webpack);
    }

    & [data-icon-token="yml"] {
      color: var(--trees-file-icon-color-yml);
    }

    & [data-icon-token="zig"] {
      color: var(--trees-file-icon-color-zig);
    }

    & [data-icon-token="zip"] {
      color: var(--trees-file-icon-color-zip);
    }
  }

  [data-icon-name="file-tree-icon-chevron"] {
    &[data-align-capitals="false"] {
      transform: translate(0, var(--trees-icon-nudge));
    }

    &[data-align-capitals="true"] {
      transform: translate(0);
    }
  }

  [data-item-section="content"] {
    text-align: start;
    text-overflow: ellipsis;
    flex: 0 auto;
    min-width: 0;
    max-width: 100%;
    overflow: hidden;
  }

  [data-item-section="decoration"] {
    text-align: end;
    min-width: 0;
    color: var(--trees-fg-muted);
    flex: 1 1 0;
    justify-content: flex-end;
    display: flex;
    overflow: hidden;
  }

  [data-item-section="decoration"] > span {
    text-overflow: ellipsis;
    white-space: nowrap;
    justify-content: flex-end;
    align-items: center;
    min-width: 0;
    max-width: 100%;
    display: inline-flex;
    overflow: hidden;
  }

  [data-item-section="git"], [data-item-section="action"] {
    flex: none;
    justify-content: center;
    align-items: center;
    display: flex;
  }

  [data-item-section="git"] {
    width: var(--trees-git-lane-width);
  }

  [data-item-section="action"] {
    width: var(--trees-action-lane-width);
    color: var(--trees-fg-muted);
    fill: currentColor;
    pointer-events: none;
  }

  [data-item-section="git"] > span, [data-item-section="action"] > span {
    justify-content: center;
    align-items: center;
    width: 100%;
    display: inline-flex;
  }

  [data-item-action-affordance="decorative"] {
    opacity: .85;
  }

  [data-item-rename-input] {
    appearance: none;
    width: 100%;
    min-width: 0;
    height: calc(var(--trees-row-height) - 4px);
    font-family: inherit;
    font-size: inherit;
    color: inherit;
    box-sizing: border-box;
    background-color: #0000;
    border: 0;
    outline: none;
    padding-inline: 6px;
  }

  [data-item-section="content"]:has([data-item-rename-input]) ~ [data-item-section="action"], [data-item-section="content"]:has([data-item-rename-input]) ~ [data-item-section="decoration"] {
    display: none;
  }

  [aria-expanded="false"][data-item-type="folder"] > [data-item-section="icon"] > [data-icon-name="file-tree-icon-chevron"] {
    &[data-align-capitals="true"] {
      transform: rotate(-90deg)
        translate(calc(var(--trees-icon-nudge) / 2),
          calc(var(--trees-icon-nudge) / 2));
    }

    &[data-align-capitals="false"] {
      transform: rotate(-90deg)
        translate(calc(var(--trees-icon-nudge) / 2 * -1),
          calc(var(--trees-icon-nudge) / 2));
    }
  }

  [data-item-section="spacing"] {
    height: var(--trees-row-height);
    padding-left: calc(calc(var(--trees-icon-width) / 2) - .5px);
    flex-direction: row;
    justify-content: center;
    align-items: center;
    display: flex;

    &:empty {
      padding-left: 0;
    }
  }

  [data-item-section="spacing-item"] {
    border-left: 1px solid var(--trees-indent-guide-bg);
    height: 100%;
    margin-right: calc(var(--trees-level-gap) - 1px);
    opacity: 0;
    transition: opacity .15s;
    display: inline-block;
    transform: translateX(-.25px);

    & + & {
      margin-left: calc(var(--trees-item-row-gap) + calc(var(--trees-icon-width) / 2) - .5px);
    }
  }

  :host(:hover) [data-item-section="spacing-item"] {
    opacity: .75;
  }

  [data-item-contains-git-change="true"] > [data-item-section="git"] {
    color: var(--trees-git-modified-color);
    opacity: .5;
    fill: currentColor;
  }

  [data-item-git-status] {
    & > :where([data-item-section="icon"]) > :where(:not([data-icon-name="file-tree-icon-chevron"])), & > [data-item-section="content"] {
      color: var(--trees-item-git-status-color);
    }

    & > [data-item-section="git"] {
      color: var(--trees-item-git-status-color);
      font-weight: var(--trees-font-weight-semibold);
    }
  }

  [data-item-git-status="added"] {
    --trees-item-git-status-color: var(--trees-git-added-color);
  }

  [data-item-git-status="deleted"] {
    --trees-item-git-status-color: var(--trees-git-deleted-color);
  }

  [data-item-git-status="ignored"] {
    --trees-item-git-status-color: var(--trees-git-ignored-color);

    & > [data-item-section="icon"] {
      opacity: .5;
    }
  }

  [data-item-section="git"] [data-icon-name="file-tree-icon-dot"] {
    transform: translateY(calc(.65ex - 50%));
  }

  [data-item-git-status="modified"] {
    --trees-item-git-status-color: var(--trees-git-modified-color);
  }

  [data-item-git-status="renamed"] {
    --trees-item-git-status-color: var(--trees-git-renamed-color);
  }

  [data-item-git-status="untracked"] {
    --trees-item-git-status-color: var(--trees-git-untracked-color);
  }

  [data-item-drag-target="true"] {
    background-color: var(--trees-selected-bg);
  }

  [data-item-dragging="true"] {
    opacity: .5;
  }

  [data-item-section="lock"] {
    color: var(--trees-fg-muted);
    flex: none;
    align-items: center;
    margin-left: auto;
    display: flex;
  }

  [data-item-section="lock"] svg {
    display: block;
  }

  [data-type="header-slot"] {
    flex: none;
    display: block;
  }

  [data-type="context-menu-wash"] {
    z-index: 3;
    touch-action: none;
    background-color: #0000;
    position: absolute;
    inset: 0;
  }

  [data-type="context-menu-anchor"] {
    top: 0;
    right: var(--trees-context-menu-trigger-inline-offset);
    z-index: 4;
    align-items: center;
    display: none;
    position: absolute;

    &[data-visible="true"] {
      display: flex;
    }
  }

  [data-file-tree-virtualized-root="true"][data-is-scrolling] [data-type="context-menu-anchor"] {
    display: none;
  }

  [data-type="context-menu-anchor"] > slot[name="context-menu"] {
    flex: 0 0 0;
    width: 0;
    min-width: 0;
    display: block;
    overflow: visible;
  }

  [data-type="context-menu-trigger"] {
    all: unset;
    width: var(--trees-action-lane-width);
    color: var(--trees-fg-muted);
    fill: currentColor;
    cursor: pointer;
    font-family: var(--trees-font-family);
    font-size: var(--trees-font-size);
    border-top-right-radius: var(--trees-border-radius);
    border-bottom-right-radius: var(--trees-border-radius);
    margin: var(--trees-focus-ring-width);
    height: calc(var(--trees-row-height) - var(--trees-focus-ring-width) * 2);
    border-width: 0;
    justify-content: center;
    align-items: center;
    transition: color .12s;
    display: flex;
  }

  [data-type="context-menu-trigger"]:hover, [data-type="context-menu-trigger"][aria-expanded="true"] {
    color: var(--trees-fg);
  }

  [data-truncate-container] {
    --truncate-internal-marker-fade-width: var(--truncate-marker-fade-width, 2px);
    --truncate-internal-marker-gap: var(--truncate-marker-gap, 0px);
    --truncate-internal-marker-opacity: var(--truncate-marker-opacity, 50%);
    --truncate-internal-middle-marker-opacity: var(--truncate-middle-marker-opacity, 80%);
    --truncate-internal-marker-background-color: var(--truncate-marker-background-color, light-dark(#fff, #000));
    --truncate-internal-marker-background-overlay-color: var(--truncate-marker-background-overlay-color, transparent);
    --truncate-internal-marker-block-inset: var(--truncate-marker-block-inset, 0px);
    --truncate-internal-marker-fade-out-duration: var(--truncate-marker-fade-out-duration, 0s);
    --truncate-internal-marker-fade-in-duration: var(--truncate-marker-fade-in-duration, .1s);
    --truncate-internal-fade-marker-color: var(--truncate-fade-marker-color, #000);
    --truncate-internal-fade-marker-width: var(--truncate-fade-marker-width, .2lh);
    --truncate-internal-single-line-height: 1lh;
    height: var(--truncate-internal-single-line-height);
    min-width: 0;
    margin-top: -1px;
    margin-bottom: -1px;
    overflow: hidden;
  }

  [data-truncate-marker] {
    height: var(--truncate-internal-single-line-height);
    padding-block: var(--truncate-internal-marker-block-inset);
    box-sizing: border-box;
    z-index: 2;
    color: color-mix(in srgb,
      currentColor var(--truncate-internal-marker-opacity),
      transparent);
    opacity: 0;
    transition: opacity var(--truncate-internal-marker-fade-out-duration)
      ease-in-out;
    background-clip: content-box;
    align-items: center;
    display: flex;
    position: absolute;
  }

  @container measure (height > 1lh) {
    [data-truncate-marker] {
      opacity: 1;
      transition: opacity var(--truncate-internal-marker-fade-in-duration)
        ease-in-out;
    }
  }

  [data-truncate-grid] {
    display: grid;
    position: relative;
  }

  [data-truncate-content="visible"] {
    white-space: nowrap;
  }

  [data-truncate-content="overflow"] {
    opacity: 0;
    pointer-events: none;
    user-select: none;
    word-break: break-all;
    margin-top: calc(-1 * var(--truncate-internal-single-line-height));
  }

  [data-truncate-marker-cell] {
    user-select: none;
    pointer-events: none;
    overflow: visible;
    container: measure / size;
  }

  [data-truncate-container="truncate"] {
    & [data-truncate-grid] {
      grid-template-columns: minmax(0, max-content) 0;
    }

    & [data-truncate-marker] {
      right: 0;
    }

    & [data-truncate-fade] {
      margin-right: calc(-2 * var(--truncate-internal-fade-marker-width));
    }
  }

  [data-truncate-container="fruncate"] {
    & [data-truncate-grid] {
      grid-template-columns: 0 minmax(0, max-content) auto;
    }

    & [data-truncate-content] {
      direction: rtl;
    }

    & [data-truncate-content] > span {
      unicode-bidi: plaintext;
    }

    & [data-truncate-fade] {
      margin-left: calc(-2 * var(--truncate-internal-fade-marker-width));
    }
  }

  [data-truncate-variant="default"] {
    & [data-truncate-marker] {
      background-color: var(--truncate-internal-marker-background-color);
      background-image: linear-gradient(var(--truncate-internal-marker-background-overlay-color),
        var(--truncate-internal-marker-background-overlay-color));
    }

    & [data-truncate-marker]:after, & [data-truncate-marker]:before {
      content: "";
      width: calc(var(--truncate-internal-marker-fade-width) +
          var(--truncate-internal-marker-gap));
      height: max(0px,
        calc(var(--truncate-internal-single-line-height) -
            var(--truncate-internal-marker-block-inset) * 2));
      background-color: var(--truncate-internal-marker-background-color);
      background-image: linear-gradient(var(--truncate-internal-marker-background-overlay-color),
        var(--truncate-internal-marker-background-overlay-color));
      -webkit-mask-image: linear-gradient(var(--truncate-internal-fade-dir),
        #000 0%,
        #000 var(--truncate-internal-marker-gap),
        transparent 100%);
      mask-image: linear-gradient(var(--truncate-internal-fade-dir),
        #000 0%,
        #000 var(--truncate-internal-marker-gap),
        transparent 100%);
      position: absolute;
      inset-block-start: var(--truncate-internal-marker-block-inset);
    }

    & [data-truncate-marker]:after {
      --truncate-internal-fade-dir: to right;
      right: calc(-1 *
          (
            var(--truncate-internal-marker-fade-width) +
              var(--truncate-internal-marker-gap)
          ));
    }

    & [data-truncate-marker]:before {
      --truncate-internal-fade-dir: to left;
      left: calc(-1 *
          (
            var(--truncate-internal-marker-fade-width) +
              var(--truncate-internal-marker-gap)
          ));
    }
  }

  [data-truncate-variant="fade"] {
    & [data-truncate-marker] {
      background: none;
    }
  }

  [data-truncate-fade] {
    box-shadow: 0 0 calc(var(--truncate-internal-fade-marker-width) / 2)
        var(--truncate-internal-fade-marker-color),
      0 0 var(--truncate-internal-fade-marker-width)
        var(--truncate-internal-fade-marker-color);
    width: calc(var(--truncate-internal-fade-marker-width) * 2);
    height: calc(var(--truncate-internal-single-line-height) -
        (var(--truncate-internal-fade-marker-width) * 2));
    margin: var(--truncate-internal-fade-marker-width) 0;
  }

  [data-truncate-group-container="middle"] {
    & [data-truncate-container] {
      --truncate-marker-opacity: var(--truncate-internal-middle-marker-opacity);
    }

    min-width: 0;
    display: flex;

    & > div {
      min-width: 0;
    }

    & > div[data-truncate-segment-priority="1"] {
      flex: 0 1 max-content;
    }

    & > div[data-truncate-segment-priority="2"] {
      flex: 0 999999 max-content;
    }
  }
}

@layer theme, unsafe;
`,de=`@layer base, unsafe;`;function fe(e){return`${de}
@layer base {
  ${e}
}`}function pe(e){return`${de}
@layer unsafe {
  ${e}
}`}var me=new WeakMap;function he(e){let t=me.get(e);if(t!=null)return t;let n=document.createElement(`div`);n.setAttribute(S,`true`);let r=document.createElement(`div`);r.style.position=`relative`,r.style.height=`200%`,n.appendChild(r),e.appendChild(n);let i=Math.max(n.offsetWidth-n.clientWidth,0);return n.remove(),me.set(e,i),i}function ge(e,t){if(!e.isConnected)return;let n=he(t);if(n==null)return;let r=t.querySelector(`style[${C}]`),i=r instanceof HTMLStyleElement?r:document.createElement(`style`);r instanceof HTMLStyleElement||(i.setAttribute(C,``),t.appendChild(i)),i.textContent=`:host { ${w}: ${n}px; }`}var _e;function ve(e){if(typeof CSSStyleSheet<`u`&&typeof CSSStyleSheet.prototype.replaceSync==`function`&&`adoptedStyleSheets`in e){_e??(_e=new CSSStyleSheet,_e.replaceSync(fe(ue)));let t=!1;try{e.adoptedStyleSheets=[_e],t=!0}catch{}if(t){e.querySelector(`style[${b}]`)?.remove();return}}if(e.querySelector(`style[data-file-tree-style]`)==null){let t=document.createElement(`style`);t.setAttribute(b,``),t.textContent=fe(ue),e.prepend(t)}}function ye(e,t){be(e,t),ve(t),ge(e,t)}function be(e,t){let n=e.querySelector(`template[shadowrootmode="open"], template[data-file-tree-shadowrootmode="open"]`);n instanceof HTMLTemplateElement&&(t.childNodes.length>0||(t.appendChild(n.content.cloneNode(!0)),n.hasAttribute(`shadowrootmode`)&&n.remove()))}if(typeof HTMLElement<`u`&&customElements.get(`file-tree-container`)==null){class e extends HTMLElement{constructor(){super()}connectedCallback(){let e=this.shadowRoot??this.attachShadow({mode:`open`});ye(this,e)}}if(customElements.define(y,e),typeof document<`u`)for(let e of Array.from(document.querySelectorAll(y)))e instanceof HTMLElement&&ye(e,e.shadowRoot??e.attachShadow({mode:`open`}))}var xe=5,Se=32,Ce=128;function we(){return{childIdByNameId:new Map,childIds:[],childPositionById:new Map,childVisibleChunkSums:null,totalChildSubtreeNodeCount:0,totalChildVisibleSubtreeCount:0}}function Te(){return{childIdByNameId:null,childIds:[],childPositionById:null,childVisibleChunkSums:null,totalChildSubtreeNodeCount:0,totalChildVisibleSubtreeCount:0}}function Ee(e,t){if(t.childIdByNameId!=null)return t.childIdByNameId;let n=new Map;for(let r of t.childIds){let t=e[r];t!=null&&n.set(t.nameId,r)}return t.childIdByNameId=n,n}function De(e){if(e.childPositionById!=null)return e.childPositionById;let t=new Map;for(let n=0;n<e.childIds.length;n++){let r=e.childIds[n];r!=null&&t.set(r,n)}return e.childPositionById=t,t}function Oe(e,t){e.childPositionById!=null&&e.childPositionById.set(t,e.childIds.length),e.childIds.push(t)}function ke(e,t){if(e.childPositionById!=null)for(let n=t;n<e.childIds.length;n++){let t=e.childIds[n];t!=null&&e.childPositionById.set(t,n)}}function Ae(e,t){let n=0,r=0;for(let i of t.childIds){let t=e[i];t!=null&&(n+=t.subtreeNodeCount,r+=t.visibleSubtreeCount)}t.totalChildSubtreeNodeCount=n,t.totalChildVisibleSubtreeCount=r,Pe(e,t)}function je(e,t,n,r){if(e.totalChildSubtreeNodeCount+=n,e.totalChildVisibleSubtreeCount+=r,e.childVisibleChunkSums==null||r===0)return;let i=De(e).get(t);if(i===void 0)return;let a=i>>xe;e.childVisibleChunkSums[a]+=r}function Me(e,t,n){let r=t.childVisibleChunkSums;if(r!=null){let i=n,a=0;for(let o of r){if(i<o){let r=Fe(e,t,a,i);return{...r,childVisibleIndex:n-r.localVisibleIndex}}i-=o,a+=Se}throw Error(`Visible child index ${String(n)} is out of range`)}let i=n;for(let r=0;r<t.childIds.length;r++){let a=t.childIds[r];if(a==null)continue;let o=e[a];if(o!=null){if(i<o.visibleSubtreeCount)return{childIndex:r,childVisibleIndex:n-i,localVisibleIndex:i};i-=o.visibleSubtreeCount}}throw Error(`Visible child index ${String(n)} is out of range`)}function Ne(e,t,n){let r=0,i=t.childVisibleChunkSums,a=0;if(i!=null){let e=n>>xe;for(let t=0;t<e;t+=1)r+=i[t]??0;a=e<<xe}for(let i=a;i<n;i+=1){let n=t.childIds[i];if(n==null)continue;let a=e[n];a!=null&&(r+=a.visibleSubtreeCount)}return r}function Pe(e,t){if(t.childIds.length<Ce){t.childVisibleChunkSums=null;return}let n=Math.ceil(t.childIds.length/Se),r=new Int32Array(n);for(let n=0;n<t.childIds.length;n++){let i=t.childIds[n];if(i==null)continue;let a=e[i];a!=null&&(r[n>>xe]+=a.visibleSubtreeCount)}t.childVisibleChunkSums=r}function Fe(e,t,n,r){let i=Math.min(t.childIds.length,n+Se),a=r;for(let r=n;r<i;r++){let n=t.childIds[r];if(n==null)continue;let i=e[n];if(i!=null){if(a<i.visibleSubtreeCount)return{childIndex:r,localVisibleIndex:a};a-=i.visibleSubtreeCount}}throw Error(`Visible child index ${String(r)} is out of range`)}var Ie=7,M=3,Le=8,Re=4;function ze(e,t,n=0){return e<<Re|n<<M|t}function Be(e){return e.depthAndFlags>>>Re}function Ve(e){return(e.depthAndFlags&Le)>>M}function N(e){return(e.depthAndFlags&Le)!==0}function He(e){return e.depthAndFlags&Ie}function P(e,t){return(He(e)&t)!==0}function Ue(e,t){e.depthAndFlags|=t}function We(e,t){e.depthAndFlags=ze(t,He(e),Ve(e))}var Ge=Symbol(`benchmarkInstrumentation`);function Ke(e,t){return t==null||Object.defineProperty(e,Ge,{configurable:!0,enumerable:!1,value:t,writable:!1}),e}function qe(e){return e==null?null:e[Ge]??null}function F(e,t,n){return e==null?n():e.measurePhase(t,n)}function Je(e,t,n){Number.isFinite(n)&&e!=null&&e.setCounter(t,n)}function Ye(e){return e>=48&&e<=57}function Xe(e){let t=[],n=0,r=0;for(;r<e.length;){for(;r<e.length&&!Ye(e.charCodeAt(r));)r+=1;if(r>=e.length)break;r>n&&t.push(e.slice(n,r));let i=0;for(;r<e.length&&Ye(e.charCodeAt(r));)i=i*10+(e.charCodeAt(r)-48),r+=1;t.push(i),n=r}return(n<e.length||t.length===0)&&t.push(e.slice(n)),t}function Ze(e){let t=e.toLowerCase();return{lowerValue:t,tokens:Xe(t)}}function Qe(e,t){let n=Math.min(e.length,t.length);for(let r=0;r<n;r++){let n=e[r],i=t[r];if(n===i)continue;if(typeof n==`number`&&typeof i==`number`)return n<i?-1:1;let a=String(n),o=String(i);if(a!==o)return a<o?-1:1}return e.length===t.length?0:e.length<t.length?-1:1}function $e(e,t){if(e.tokens.length===1&&t.tokens.length===1&&typeof e.tokens[0]==`string`&&typeof t.tokens[0]==`string`)return e.lowerValue===t.lowerValue?0:e.lowerValue<t.lowerValue?-1:1;let n=Qe(e.tokens,t.tokens);return n===0?e.lowerValue===t.lowerValue?0:e.lowerValue<t.lowerValue?-1:1:n}function et(e,t,n){let r=$e(n(e),n(t));return r===0?e===t?0:e<t?-1:1:r}function tt(e,t){return et(e,t,Ze)}function I(e,t){return t===e.segments.length-1?+!!e.isDirectory:1}function nt(e,t){let n=Math.min(e.segments.length,t.segments.length);for(let r=0;r<n;r++){let n=e.segments[r],i=t.segments[r];if(n===i)continue;let a=I(e,r);return a===I(t,r)?tt(n,i):a===1?-1:1}return e.segments.length===t.segments.length?e.isDirectory===t.isDirectory?0:e.isDirectory?-1:1:e.segments.length<t.segments.length?-1:1}function rt(e,t){return nt(e,t)}function it(e,t,n){let r=e=>{let t=n.get(e);if(t!=null)return t;let r=Ze(e);return n.set(e,r),r},i=Math.min(e.segments.length,t.segments.length);for(let n=0;n<i;n++){let i=e.segments[n],a=t.segments[n];if(i===a)continue;let o=I(e,n);return o===I(t,n)?et(i,a,r):o===1?-1:1}return e.segments.length===t.segments.length?e.isDirectory===t.isDirectory?0:e.isDirectory?-1:1:e.segments.length<t.segments.length?-1:1}function at(e,t){let n=e.sortKeyById[t];if(n!==void 0)return n;let r=Ze(e.valueById[t]);return e.sortKeyById[t]=r,r}function ot(e={}){return{flattenEmptyDirectories:e.flattenEmptyDirectories!==!1,sort:e.sort??`default`}}function st(e){let t=e.length>0&&e.charCodeAt(e.length-1)===47,n=t?e.length-1:e.length,r=[],i=0;for(let t=0;t<n;t++)e.charCodeAt(t)===47&&(r.push(e.slice(i,t)),i=t+1);return r.push(e.slice(i,n)),{hasTrailingSlash:t,segments:r}}function ct(e){let{hasTrailingSlash:t,segments:n}=st(e);return{basename:n[n.length-1]??``,isDirectory:t,path:e,segments:n}}function lt(e){if(e.length===0)return{requiresDirectory:!1,segments:[]};let{hasTrailingSlash:t,segments:n}=st(e);return{requiresDirectory:t,segments:n}}function ut(){let e=new Map;return e.set(``,0),{idByValue:e,valueById:[``],sortKeyById:[Ze(``)]}}function dt(e,t){let n=e.idByValue.get(t);if(n!==void 0)return n;let r=e.valueById.length;return e.idByValue.set(t,r),e.valueById.push(t),r}function L(e,t){let n=e.valueById[t];if(n===void 0)throw Error(`Unknown segment ID: ${String(t)}`);return n}var ft=Symbol(`pathStorePreparedInputKind`);function pt(e,t){return e[ft]=t,e}function mt(e){return{basename:e.basename,depth:e.segments.length,isDirectory:e.isDirectory,path:e.path,segments:e.segments}}function ht(e,t,n){return n==="default"?rt(e,t):n(mt(e),mt(t))}function R(){return{depthAndFlags:ze(0,3,1),nameId:0,parentId:0,subtreeNodeCount:1,visibleSubtreeCount:1}}function z(e,t){let n=Math.min(e.length,t.length);for(let r=0;r<n;r++)if(e[r]!==t[r])return r;return n}function gt(e){return e.isDirectory?e.segments.length:e.segments.length-1}function _t(e){return Array.isArray(e)&&e.every(e=>typeof e==`object`&&!!e&&typeof e.path==`string`&&Array.isArray(e.segments)&&typeof e.basename==`string`&&typeof e.isDirectory==`boolean`)}function vt(e){return Array.isArray(e)&&e.every(e=>typeof e==`string`)}function yt(e,t={}){return B(e,t).map(e=>e.path)}function bt(e,t={}){let n=B(e,t);return pt({paths:n.map(e=>e.path),preparedPaths:n},`prepared`)}function xt(e){let t=e.length,n=!1;for(let r=0;r<t;r+=1){let t=e[r];if(t.length>0&&t.charCodeAt(t.length-1)===47){n=!0;break}}return pt({paths:e,presortedPaths:e,presortedPathsContainDirectories:n},`presorted`)}function St(e){let t=e,n=t.preparedPaths;if(t[ft]===`prepared`&&n!=null)return n;if(!_t(n))throw Error(`preparedInput must come from PathStore.prepareInput()`);return n}function Ct(e){let t=e;return t[ft]===`presorted`&&t.presortedPaths!=null||vt(t.presortedPaths)?t.presortedPaths:null}function wt(e){let t=e;return typeof t.presortedPathsContainDirectories==`boolean`?t.presortedPathsContainDirectories:null}function B(e,t={}){let n=ot(t),r=qe(t);Je(r,`workload.inputFiles`,e.length);let i=F(r,`store.preparePathEntries.parse`,()=>e.map(e=>ct(e)));return F(r,`store.preparePathEntries.sort`,()=>i.sort((e,t)=>ht(e,t,n.sort))),i}var Tt=class{directories=new Map;directoryStack=[0];presortedDirectoryNodeIds=[];initialExpandedPathSet;createdDirectoriesAllExpanded=!1;createdDirectoryCount=0;lastPreparedPath=null;nodes=[R()];options;instrumentation;segmentSortKeyCache=new Map;segmentTable=ut();hasDeferredDirectoryIndexes=!1;constructor(e={}){this.instrumentation=qe(e),this.options=ot(e);let t=e.initialExpandedPaths??null;if(t==null||t.length===0)this.initialExpandedPathSet=null;else{let e=new Set,n=t.length;for(let r=0;r<n;r+=1){let n=t[r],i=n.length;e.add(i>0&&n.charCodeAt(i-1)===47?n.slice(0,i-1):n)}this.initialExpandedPathSet=e,this.createdDirectoriesAllExpanded=!0}this.directories.set(0,we())}appendPaths(e){return F(this.instrumentation,`store.builder.appendPaths.parse`,()=>this.appendPreparedPaths(e.map(e=>ct(e))))}appendPreparedPaths(e,t=!0){return this.createdDirectoriesAllExpanded=!1,F(this.instrumentation,`store.builder.appendPreparedPaths`,()=>{for(let n of e)this.appendPreparedPath(n,t)}),this}appendPresortedPaths(e,t=null){return F(this.instrumentation,`store.builder.appendPresortedPaths`,()=>{if(t===!1){this.appendPresortedFilePaths(e);return}this.createdDirectoriesAllExpanded=!1;let n=null,r=0,i=this.nodes,a=this.segmentTable,o=a.idByValue,s=a.valueById,c=this.directoryStack,l=0,u=``,d=0;for(let t of e){if(n===t)throw Error(`Duplicate path: "${t}"`);let e=t.length>0&&t.charCodeAt(t.length-1)===47,a=e?t.length-1:t.length,f=0,p=0;if(n!=null){if(u.length>0&&t.length>u.length&&t.startsWith(u))f=d,p=u.length;else{let r=Math.min(a,n.length),i=!0;for(let e=0;e<r;e++){let r=t.charCodeAt(e);if(r!==n.charCodeAt(e)){i=!1;break}r===47&&(f++,p=e+1)}i&&e&&r===a&&n.length>a&&n.charCodeAt(a)===47&&(f++,p=a+1)}}l=f,r=f;let m=p,h=t.indexOf(`/`,m);for(;h>=0&&h<a;){let e=c[l];if(e===void 0)throw Error(`Directory stack underflow while building the path store`);r++;let n=t.slice(m,h),a=o.get(n);a===void 0&&(a=s.length,o.set(n,a),s.push(n));let u=i.length;i.push({depthAndFlags:ze(r,0,1),nameId:a,parentId:e,subtreeNodeCount:1,visibleSubtreeCount:1}),this.recordCreatedDirectoryPath(t.slice(0,h)),l++,c[l]=u,m=h+1,h=t.indexOf(`/`,m)}if(e){if(m<a){let e=c[l];if(e===void 0)throw Error(`Unable to resolve directory parent for "${t}"`);r++;let n=t.slice(m,a),u=o.get(n);u===void 0&&(u=s.length,o.set(n,u),s.push(n));let d=i.length;i.push({depthAndFlags:ze(r,0,1),nameId:u,parentId:e,subtreeNodeCount:1,visibleSubtreeCount:1}),l++,c[l]=d,m=a+1}let e=c[l];if(e===void 0)throw Error(`Unable to resolve directory node for "${t}"`);this.promoteDirectoryToExplicit(e,t)}else{let e=c[l];if(e===void 0)throw Error(`Unable to resolve file parent for "${t}"`);let n=t.slice(m),a=o.get(n);a===void 0&&(a=s.length,o.set(n,a),s.push(n)),i.push({depthAndFlags:ze(r+1,0),nameId:a,parentId:e,subtreeNodeCount:1,visibleSubtreeCount:1})}m!==u.length&&(u=t.substring(0,m),d=r),n=t}c.length=l+1,n!=null&&(this.lastPreparedPath=ct(n)),this.hasDeferredDirectoryIndexes=!0}),this}appendPresortedFilePaths(e){let t=null,n=0,r=this.nodes,i=this.segmentTable,a=i.idByValue,o=i.valueById,s=this.directoryStack,c=0,l=``,u=0;for(let i of e){if(t===i)throw Error(`Duplicate path: "${i}"`);let e=i.length,d=0,f=0;if(t!=null){if(l.length>0&&i.length>l.length&&i.startsWith(l))d=u,f=l.length;else{let n=Math.min(e,t.length);for(let e=0;e<n;e++){let n=i.charCodeAt(e);if(n!==t.charCodeAt(e))break;n===47&&(d++,f=e+1)}}}c=d,n=d;let p=f,m=i.indexOf(`/`,p);for(;m>=0;){let e=s[c];if(e===void 0)throw Error(`Directory stack underflow while building the path store`);n++;let t=i.slice(p,m),l=a.get(t);l===void 0&&(l=o.length,a.set(t,l),o.push(t));let u=r.length;r.push({depthAndFlags:ze(n,0,1),nameId:l,parentId:e,subtreeNodeCount:1,visibleSubtreeCount:1}),this.recordCreatedDirectoryPath(i.slice(0,m)),this.presortedDirectoryNodeIds.push(u),c++,s[c]=u,p=m+1,m=i.indexOf(`/`,p)}let h=s[c];if(h===void 0)throw Error(`Unable to resolve file parent for "${i}"`);let g=i.slice(p),_=a.get(g);_===void 0&&(_=o.length,a.set(g,_),o.push(g)),r.push({depthAndFlags:ze(n+1,0),nameId:_,parentId:h,subtreeNodeCount:1,visibleSubtreeCount:1}),p!==l.length&&(l=i.substring(0,p),u=n),t=i}s.length=c+1,t!=null&&(this.lastPreparedPath=ct(t)),this.hasDeferredDirectoryIndexes=!0}finish(e={}){let t=e.skipSubtreeCountPass===!0;return this.hasDeferredDirectoryIndexes?(F(this.instrumentation,`store.builder.buildDirectoryIndexes`,()=>this.buildPresortedFinish(t)),this.hasDeferredDirectoryIndexes=!1):t||F(this.instrumentation,`store.builder.computeSubtreeCounts`,()=>this.computeSubtreeCounts(0)),{directories:this.directories,nodes:this.nodes,options:this.options,rootId:0,segmentTable:this.segmentTable,presortedDirectoryNodeIds:this.presortedDirectoryNodeIds.length>0?this.presortedDirectoryNodeIds:null}}didMatchAllInitialExpandedPaths(){return this.createdDirectoriesAllExpanded&&this.initialExpandedPathSet!=null&&this.createdDirectoryCount===this.initialExpandedPathSet.size}appendPreparedPath(e,t){if(this.hasDeferredDirectoryIndexes&&=(this.buildDirectoryIndexes(),!1),this.lastPreparedPath!=null){if(e.path===this.lastPreparedPath.path)throw Error(`Duplicate path: "${e.path}"`);if(t&&(this.options.sort==="default"?it(this.lastPreparedPath,e,this.segmentSortKeyCache):ht(this.lastPreparedPath,e,this.options.sort))>0)throw Error(`Builder input must be sorted before appendPaths(): "${e.path}"`)}let n=this.lastPreparedPath,r=gt(e),i=n==null?0:gt(n),a=n==null?0:z(n.segments,e.segments),o=Math.min(a,r,i);this.directoryStack.length=o+1;for(let n=o;n<r;n++){let r=this.directoryStack[this.directoryStack.length-1];if(r===void 0)throw Error(`Directory stack underflow while building the path store`);let i=t?this.getOrCreateDirectoryChild(r,e.segments[n]):this.createDirectoryChild(r,e.segments[n]);this.directoryStack.push(i)}if(e.isDirectory){let t=this.directoryStack[this.directoryStack.length-1];if(t===void 0)throw Error(`Unable to resolve directory node for "${e.path}"`);this.promoteDirectoryToExplicit(t,e.path),this.lastPreparedPath=e;return}let s=this.directoryStack[this.directoryStack.length-1];if(s===void 0)throw Error(`Unable to resolve file parent for "${e.path}"`);t?this.createFileChild(s,e.basename,e.path):this.createFileChildUnchecked(s,e.basename),this.lastPreparedPath=e}recordCreatedDirectoryPath(e){this.createdDirectoriesAllExpanded&&this.initialExpandedPathSet!=null&&(this.createdDirectoryCount+=1,this.initialExpandedPathSet.has(e)||(this.createdDirectoriesAllExpanded=!1))}createFileChild(e,t,n){let r=dt(this.segmentTable,t),i=this.getDirectoryIndex(e),a=i.childIdByNameId;if(a!=null&&a.get(r)!==void 0)throw Error(`Path collides with an existing entry: "${n}"`);let o=this.nodes[e];if(o===void 0)throw Error(`Unknown parent node ID: ${String(e)}`);let s=this.nodes.length;return this.nodes.push({depthAndFlags:ze(Be(o)+1,0),nameId:r,parentId:e,subtreeNodeCount:1,visibleSubtreeCount:1}),a?.set(r,s),Oe(i,s),s}createFileChildUnchecked(e,t){let n=dt(this.segmentTable,t),r=this.getDirectoryIndex(e),i=this.nodes[e];if(i===void 0)throw Error(`Unknown parent node ID: ${String(e)}`);let a=this.nodes.length;return this.nodes.push({depthAndFlags:ze(Be(i)+1,0),nameId:n,parentId:e,subtreeNodeCount:1,visibleSubtreeCount:1}),r.childIdByNameId!=null&&r.childIdByNameId.set(n,a),Oe(r,a),a}getOrCreateDirectoryChild(e,t){let n=dt(this.segmentTable,t),r=this.getDirectoryIndex(e);if(r.childIdByNameId!=null){let e=r.childIdByNameId.get(n);if(e!==void 0){let n=this.nodes[e];if(n!=null&&!N(n))throw Error(`Path collides with an existing file while creating directory "${t}"`);return e}}let i=this.nodes[e];if(i===void 0)throw Error(`Unknown parent node ID: ${String(e)}`);let a=this.nodes.length;return this.nodes.push({depthAndFlags:ze(Be(i)+1,0,1),nameId:n,parentId:e,subtreeNodeCount:1,visibleSubtreeCount:1}),r.childIdByNameId!=null&&r.childIdByNameId.set(n,a),Oe(r,a),this.directories.set(a,we()),a}createDirectoryChild(e,t){let n=dt(this.segmentTable,t),r=this.getDirectoryIndex(e),i=this.nodes[e];if(i===void 0)throw Error(`Unknown parent node ID: ${String(e)}`);let a=this.nodes.length;return this.nodes.push({depthAndFlags:ze(Be(i)+1,0,1),nameId:n,parentId:e,subtreeNodeCount:1,visibleSubtreeCount:1}),r.childIdByNameId!=null&&r.childIdByNameId.set(n,a),Oe(r,a),this.directories.set(a,we()),a}promoteDirectoryToExplicit(e,t){let n=this.nodes[e];if(n===void 0)throw Error(`Unknown directory node ID: ${String(e)}`);if(!N(n))throw Error(`Path is not a directory: "${t}"`);if(P(n,1))throw Error(`Duplicate path: "${t}"`);Ue(n,1)}getDirectoryIndex(e){let t=this.directories.get(e);if(t!==void 0)return t;throw Error(`Unknown directory child index for node ${String(e)}`)}buildPresortedFinish(e){let t=this.nodes,n=this.directories;n.set(0,Te());let r=-1,i=null;for(let e=1;e<t.length;e++){let a=t[e];if(a==null)continue;if(N(a)){let t=Te();n.set(e,t),r=e,i=t}let o;a.parentId===r?o=i:(o=n.get(a.parentId),r=a.parentId,i=o??null),o?.childIds.push(e)}if(!e)for(let e=t.length-1;e>=1;e--){let n=t[e];if(n==null)continue;let r=t[n.parentId];r!=null&&(r.subtreeNodeCount+=n.subtreeNodeCount,r.visibleSubtreeCount+=n.visibleSubtreeCount)}}buildDirectoryIndexes(){let e=this.nodes;for(let t=1;t<e.length;t++){let n=e[t];if(n==null)continue;N(n)&&this.directories.set(t,we());let r=this.directories.get(n.parentId);r!=null&&(r.childIdByNameId!=null&&r.childIdByNameId.set(n.nameId,t),Oe(r,t))}}computeSubtreeCounts(e){let t=this.nodes[e];if(t===void 0)throw Error(`Unknown node ID: ${String(e)}`);if(!N(t))return t.subtreeNodeCount=1,t.visibleSubtreeCount=1,1;let n=this.getDirectoryIndex(e),r=1;for(let e of n.childIds)r+=this.computeSubtreeCounts(e);return Ae(this.nodes,n),t.subtreeNodeCount=r,t.visibleSubtreeCount=r,r}};function V(e,t=`closed`,n=null){let r=Dt(t);return{activeNodeCount:e.nodes.length-1,collapsedDirectoryIds:new Set,collapseNewDirectoriesByDefault:!1,defaultExpansion:r,directoriesOpenByDefault:r===`open`,hasCollapsedDirectoryOverrides:!1,directoryLoadInfoById:new Map,expandedDirectoryIds:new Set,instrumentation:n,listeners:new Map,pathCacheByNodeId:new Map([[e.rootId,{path:``,version:0}]]),pathCacheVersion:0,snapshot:e,transactionStack:[]}}function Et(){return{affectedAncestorIds:new Set,affectedNodeIds:new Set,events:[]}}function Dt(e){if(typeof e!=`number`)return e;if(!Number.isInteger(e)||e<0)throw Error(`initialExpansion must be "open", "closed", or a non-negative integer depth. Received: ${String(e)}`);return e}function Ot(e,t){return P(t,2)||e.defaultExpansion===`open`?!0:e.defaultExpansion!==`closed`&&Be(t)<=e.defaultExpansion}function H(e,t,n=e.snapshot.nodes[t]){return n==null||!N(n)?!1:e.directoriesOpenByDefault&&!e.hasCollapsedDirectoryOverrides?!0:e.collapsedDirectoryIds.has(t)?!1:e.expandedDirectoryIds.has(t)?!0:Ot(e,n)}function kt(e,t,n,r=e.snapshot.nodes[t]){if(r==null||!N(r))return;let i=Ot(e,r);if(n){if(i){e.collapsedDirectoryIds.delete(t),e.hasCollapsedDirectoryOverrides=e.collapsedDirectoryIds.size>0;return}e.expandedDirectoryIds.add(t)}else i?(e.collapsedDirectoryIds.add(t),e.hasCollapsedDirectoryOverrides=!0):e.expandedDirectoryIds.delete(t)}function At(e,t){let n=e.directoryLoadInfoById.get(t);if(n!=null)return n;let r={activeAttemptId:null,errorMessage:null,nextAttemptId:1,state:`loaded`};return e.directoryLoadInfoById.set(t,r),r}function jt(e,t){return e.directoryLoadInfoById.get(t)?.state??`loaded`}function Mt(e,t){let n=At(e,t);if(n.state===`loading`&&n.activeAttemptId!=null)return{attemptId:n.activeAttemptId,nodeId:t,reused:!0};let r=n.nextAttemptId;return n.activeAttemptId=r,n.errorMessage=null,n.nextAttemptId+=1,n.state=`loading`,{attemptId:r,nodeId:t,reused:!1}}function Nt(e,t){let n=At(e,t);n.activeAttemptId=null,n.errorMessage=null,n.state=`unloaded`}function Pt(e,t,n){let r=e.directoryLoadInfoById.get(t);return r==null||r.activeAttemptId!==n?!1:(r.activeAttemptId=null,r.errorMessage=null,r.state=`loaded`,!0)}function Ft(e,t,n){return e.directoryLoadInfoById.get(t)?.activeAttemptId===n}function It(e,t,n,r){let i=e.directoryLoadInfoById.get(t);return i==null||i.activeAttemptId!==n?!1:(i.activeAttemptId=null,i.errorMessage=r??null,i.state=`error`,!0)}function Lt(e,t){e.directoryLoadInfoById.delete(t)}function Rt(e,t,n){let r=n,i=e.listeners.get(t);return i==null?e.listeners.set(t,new Set([r])):i.add(r),()=>{let n=e.listeners.get(t);n!=null&&(n.delete(r),n.size===0&&e.listeners.delete(t))}}function zt(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],canonicalChanged:!0,operation:`add`,path:e.path,projectionChanged:e.projectionChanged,visibleCountDelta:null}}function Bt(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],canonicalChanged:!0,operation:`remove`,path:e.path,projectionChanged:e.projectionChanged,recursive:e.recursive,visibleCountDelta:null}}function Vt(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],canonicalChanged:!0,from:e.from,operation:`move`,projectionChanged:e.projectionChanged,to:e.to,visibleCountDelta:null}}function Ht(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],canonicalChanged:!1,operation:`expand`,path:e.path,projectionChanged:!0,visibleCountDelta:null}}function Ut(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],canonicalChanged:!1,operation:`collapse`,path:e.path,projectionChanged:!0,visibleCountDelta:null}}function Wt(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],canonicalChanged:!1,operation:`mark-directory-unloaded`,path:e.path,projectionChanged:e.projectionChanged,visibleCountDelta:null}}function Gt(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],attemptId:e.attemptId,canonicalChanged:!1,operation:`begin-child-load`,path:e.path,projectionChanged:e.projectionChanged,reused:e.reused,visibleCountDelta:null}}function Kt(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],attemptId:e.attemptId,canonicalChanged:e.childEvents.some(e=>e.canonicalChanged),childEvents:e.childEvents,operation:`apply-child-patch`,path:e.path,projectionChanged:e.projectionChanged,visibleCountDelta:null}}function qt(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],attemptId:e.attemptId,canonicalChanged:!1,operation:`complete-child-load`,path:e.path,projectionChanged:e.projectionChanged,stale:e.stale,visibleCountDelta:null}}function Jt(e){return{affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],attemptId:e.attemptId,canonicalChanged:!1,errorMessage:e.errorMessage,operation:`fail-child-load`,path:e.path,projectionChanged:e.projectionChanged,stale:e.stale,visibleCountDelta:null}}function Yt(e){return{activeNodeCountAfter:e.activeNodeCountAfter,activeNodeCountBefore:e.activeNodeCountBefore,affectedAncestorIds:e.affectedAncestorIds??[],affectedNodeIds:e.affectedNodeIds??[],cachedPathEntryCountAfter:e.cachedPathEntryCountAfter,cachedPathEntryCountBefore:e.cachedPathEntryCountBefore,canonicalChanged:!1,idsPreserved:e.idsPreserved,loadInfoEntryCountAfter:e.loadInfoEntryCountAfter,loadInfoEntryCountBefore:e.loadInfoEntryCountBefore,mode:e.mode,operation:`cleanup`,projectionChanged:e.projectionChanged,reclaimedCachedPathEntryCount:e.reclaimedCachedPathEntryCount,reclaimedLoadInfoEntryCount:e.reclaimedLoadInfoEntryCount,reclaimedNodeSlotCount:e.reclaimedNodeSlotCount,reclaimedSegmentCount:e.reclaimedSegmentCount,segmentCountAfter:e.segmentCountAfter,segmentCountBefore:e.segmentCountBefore,totalNodeSlotCountAfter:e.totalNodeSlotCountAfter,totalNodeSlotCountBefore:e.totalNodeSlotCountBefore,visibleCountDelta:null}}function U(e,t,n){return{...n,visibleCountDelta:sn(e)-t}}function Xt(e,t){let n=sn(e),r=Et();e.transactionStack.push(r);try{t()}catch(t){throw $t(e,r,!1),t}$t(e,r,!0,sn(e)-n)}function Zt(e,t){let n=e.instrumentation;n==null?Qt(e,t):F(n,`store.events.record`,()=>Qt(e,t))}function Qt(e,t){let n=e.transactionStack[e.transactionStack.length-1]??null;n==null?an(e,t):(n.events.push(t),rn(n,t))}function $t(e,t,n,r=null){if(e.transactionStack.pop()!==t)throw Error(`Transaction stack underflow`);if(!n)return;let i=e.transactionStack[e.transactionStack.length-1]??null;if(i!=null){let n=e.instrumentation;n==null?nn(i,t):F(n,`store.events.batch.merge`,()=>nn(i,t));return}let a=en(t,r),o=e.instrumentation;o==null?an(e,a):F(o,`store.events.batch.commit`,()=>an(e,a))}function en(e,t){return{affectedAncestorIds:[...e.affectedAncestorIds],affectedNodeIds:[...e.affectedNodeIds],canonicalChanged:e.events.some(e=>e.canonicalChanged),events:[...e.events],operation:`batch`,projectionChanged:e.events.some(e=>e.projectionChanged),visibleCountDelta:t}}function tn(e,t){for(let n of t.affectedAncestorIds)e.affectedAncestorIds.add(n);for(let n of t.affectedNodeIds)e.affectedNodeIds.add(n)}function nn(e,t){for(let n of t.events)e.events.push(n);tn(e,t)}function rn(e,t){for(let n of t.affectedNodeIds)e.affectedNodeIds.add(n);for(let n of t.affectedAncestorIds)e.affectedAncestorIds.add(n)}function an(e,t){let n=e.instrumentation;n==null?on(e,t):F(n,`store.events.emit`,()=>on(e,t))}function on(e,t){e.listeners.get(t.operation)?.forEach(e=>e(t)),e.listeners.get(`*`)?.forEach(e=>e(t))}function sn(e){return e.snapshot.nodes[e.snapshot.rootId]?.visibleSubtreeCount??0}function cn(e,t){if(e.snapshot.options.flattenEmptyDirectories!==!0)return null;let n=e.snapshot.nodes[t];if(n==null||!N(n)||P(n,2))return null;let r=e.snapshot.directories.get(t);if(r==null||r.childIds.length!==1)return null;let i=r.childIds[0];if(i==null)return null;let a=e.snapshot.nodes[i];return a==null||!N(a)?null:i}function ln(e,t){let n=t;for(;;){let t=cn(e,n);if(t==null)return n;n=t}}function un(e,t){let n=[t],r=t;for(;;){let t=cn(e,r);if(t==null)return n;n.push(t),r=t}}function dn(e,t){let n=t==null?e.snapshot.rootId:bn(e,t);return n==null?[]:Sn(e,n)}function fn(e,t){let n=ct(t),r=n.isDirectory?n.segments:n.segments.slice(0,-1),i=Ln(e,In(e,r)),{createdNodeIds:a,directoryId:o}=Cn(e,r),s=new Set(a),c=o;if(n.isDirectory){let n=K(e,o);if(P(n,1))throw Error(`Path already exists: "${t}"`);Ue(n,1),e.pathCacheByNodeId.set(o,{path:t,version:e.pathCacheVersion}),s.add(o)}else c=Tn(e,o,n.basename),s.add(c);_n(e,o);let l=Ln(e,o);return zt({affectedAncestorIds:yn(e,c),affectedNodeIds:[...s],path:t,projectionChanged:Rn(i,l)})}function pn(e,t,n){let r=bn(e,t);if(r==null)throw Error(`Path does not exist: "${t}"`);let i=K(e,r);if(P(i,2))throw Error(`The root node cannot be removed`);if(N(i)&&G(e,r).childIds.length>0&&n.recursive!==!0)throw Error(`Cannot remove a non-empty directory without recursive: "${t}"`);let a=i.parentId,o=Ln(e,a),s=Pn(e,r);On(e,a,r,i.nameId),Fn(e,a),_n(e,a);let c=Ln(e,a);return Bt({affectedAncestorIds:yn(e,a),affectedNodeIds:s,path:t,projectionChanged:Rn(o,c),recursive:n.recursive===!0})}function mn(e,t,n,r){let i=bn(e,t);if(i==null)throw Error(`Source path does not exist: "${t}"`);let a=K(e,i);if(P(a,2))throw Error(`The root node cannot be moved`);let o=r.collision??`error`,s=Mn(e,i,n),c=Ln(e,a.parentId),l=Ln(e,s.parentId),u=L(e.snapshot.segmentTable,a.nameId),d=dt(e.snapshot.segmentTable,s.basename);if(s.parentId===a.parentId&&u===s.basename)return null;if(N(a)&&Hn(e,i,s.parentId))throw Error(`Cannot move a directory into one of its descendants`);let f=Ee(e.snapshot.nodes,G(e,s.parentId)).get(d),p=s.existingNodeId??f??null;if(p!=null&&p!==i&&Nn(e,p,o,Ve(a))===`skip`)return null;let m=a.parentId;On(e,m,i,a.nameId),a.parentId=s.parentId,a.nameId=d,e.pathCacheByNodeId.delete(i),Vn(e,i),Dn(e,s.parentId,i),Fn(e,m),e.pathCacheVersion++,_n(e,m),s.parentId!==m&&_n(e,s.parentId);let h=Ln(e,m),g=Ln(e,s.parentId);return Vt({affectedAncestorIds:[...new Set([...yn(e,m),...yn(e,s.parentId)])],affectedNodeIds:[i],from:t,projectionChanged:zn([c,l],[h,g]),to:W(e,i)})}function hn(e,t){let n=e.pathCacheByNodeId.get(t);return n!=null&&n.version===e.pathCacheVersion?n.path:null}function gn(e,t,n){return e.pathCacheByNodeId.set(t,{path:n,version:e.pathCacheVersion}),n}function W(e,t){let n=K(e,t),r=hn(e,t);if(r!=null)return r;if(P(n,2))return gn(e,t,``);let i=W(e,n.parentId),a=L(e.snapshot.segmentTable,n.nameId),o=i.length===0?a:`${i}${a}`;return gn(e,t,N(n)?`${o}/`:o)}function _n(e,t){let n=e.instrumentation;n==null?Wn(e,t):F(n,`store.recomputeCountsUpwardFrom`,()=>Wn(e,t))}function vn(e,t){let n=[[t,0]],{nodes:r,directories:i}=e.snapshot;for(;n.length>0;){let t=n[n.length-1],a=t[0],o=r[a];if(o==null||!N(o)){Un(e,a,o,!0),n.pop();continue}let s=i.get(a);if(s==null||t[1]>=s.childIds.length){Un(e,a,o,!0),n.pop();continue}let c=s.childIds[t[1]++];n.push([c,0])}}function yn(e,t){let n=[],r=t;for(;r!=null;){let t=K(e,r);if(n.push(r),r===e.snapshot.rootId)break;r=t.parentId}return n}function bn(e,t){if(t.length===0)return e.snapshot.rootId;let n=lt(t);return xn(e,n.segments,n.requiresDirectory)}function xn(e,t,n){let r=e.snapshot.rootId;for(let n of t){let t=e.snapshot.segmentTable.idByValue.get(n);if(t===void 0)return null;let i=G(e,r),a=Ee(e.snapshot.nodes,i).get(t);if(a===void 0)return null;r=a}let i=K(e,r);return n&&!N(i)?null:r}function G(e,t){let n=e.snapshot.directories.get(t);if(n===void 0)throw Error(`Unknown directory child index for node ${String(t)}`);return n}function K(e,t){let n=e.snapshot.nodes[t];if(n===void 0||P(n,4))throw Error(`Unknown node ID: ${String(t)}`);return n}function Sn(e,t){let n=e.snapshot.nodes[t];if(n===void 0||P(n,4))return[];if(!N(n))return[W(e,t)];if(G(e,t).childIds.length===0)return P(n,1)&&!P(n,2)?[W(e,t)]:[];let r=[],i=[{childIndex:0,nodeId:t}];for(;i.length>0;){let t=i[i.length-1];if(t==null)break;let n=e.snapshot.nodes[t.nodeId];if(n===void 0||P(n,4)){i.pop();continue}if(!N(n)){r.push(W(e,t.nodeId)),i.pop();continue}let a=G(e,t.nodeId);if(a.childIds.length===0){P(n,1)&&!P(n,2)&&r.push(W(e,t.nodeId)),i.pop();continue}let o=a.childIds[t.childIndex];o==null?i.pop():(t.childIndex++,i.push({childIndex:0,nodeId:o}))}return r}function Cn(e,t){let n=[],r=e.snapshot.rootId;for(let i of t){let t=dt(e.snapshot.segmentTable,i),a=G(e,r),o=Ee(e.snapshot.nodes,a).get(t);if(o!==void 0){if(!N(K(e,o)))throw Error(`Cannot create a directory that collides with an existing file: "${i}"`);r=o}else r=wn(e,r,t),n.push(r)}return{createdNodeIds:n,directoryId:r}}function wn(e,t,n){let r=K(e,t),i=e.snapshot.nodes.length;return e.snapshot.nodes.push({depthAndFlags:ze(Be(r)+1,0,1),nameId:n,parentId:t,subtreeNodeCount:1,visibleSubtreeCount:1}),e.snapshot.directories.set(i,we()),Dn(e,t,i),e.collapseNewDirectoriesByDefault&&(e.collapsedDirectoryIds.add(i),e.hasCollapsedDirectoryOverrides=!0),e.activeNodeCount++,i}function Tn(e,t,n){let r=dt(e.snapshot.segmentTable,n),i=G(e,t);if(Ee(e.snapshot.nodes,i).has(r))throw Error(`Path already exists: "${Kn(e,t,n)}"`);let a=K(e,t),o=e.snapshot.nodes.length;return e.snapshot.nodes.push({depthAndFlags:ze(Be(a)+1,0),nameId:r,parentId:t,subtreeNodeCount:1,visibleSubtreeCount:1}),Dn(e,t,o),e.activeNodeCount++,o}function En(e,t,n){let r=0,i=t.childIds.length;for(;r<i;){let a=r+i>>>1,o=t.childIds[a];o==null||kn(e,n,o)<0?i=a:r=a+1}return r}function Dn(e,t,n){let r=G(e,t),i=K(e,n);Ee(e.snapshot.nodes,r).set(i.nameId,n),je(r,n,i.subtreeNodeCount,i.visibleSubtreeCount);let a=En(e,r,n);r.childIds.splice(a,0,n),ke(r,a),Pe(e.snapshot.nodes,r)}function On(e,t,n,r){let i=G(e,t),a=De(i),o=a.get(n)??-1;Ee(e.snapshot.nodes,i).delete(r),a.delete(n);let s=e.snapshot.nodes[n];s!=null&&je(i,n,-s.subtreeNodeCount,-s.visibleSubtreeCount),o>=0&&(i.childIds.splice(o,1),ke(i,o),Pe(e.snapshot.nodes,i))}function kn(e,t,n){let r=e.snapshot.options.sort;return r==="default"?An(e,t,n):r(jn(e,t),jn(e,n))}function An(e,t,n){let r=K(e,t),i=K(e,n),a=N(r);if(a!==N(i))return a?-1:1;let o=$e(at(e.snapshot.segmentTable,r.nameId),at(e.snapshot.segmentTable,i.nameId));if(o!==0)return o;let s=L(e.snapshot.segmentTable,r.nameId),c=L(e.snapshot.segmentTable,i.nameId);return s===c?t<n?-1:1:s<c?-1:1}function jn(e,t){let n=K(e,t),r=W(e,t),i=N(n),a=i?r.slice(0,-1):r;return{basename:L(e.snapshot.segmentTable,n.nameId),depth:Be(n),isDirectory:i,path:r,segments:a.length===0?[]:a.split(`/`)}}function Mn(e,t,n){let r=K(e,t),i=bn(e,n);if(i!=null){let t=K(e,i);if(N(t))return{basename:L(e.snapshot.segmentTable,r.nameId),existingNodeId:null,parentId:i};let a=lt(n).segments;return{basename:a[a.length-1]??``,existingNodeId:i,parentId:t.parentId}}let a=lt(n),o=a.segments[a.segments.length-1]??``,s=a.segments.slice(0,-1),c=s.length===0?e.snapshot.rootId:xn(e,s,!0);if(c==null)throw Error(`Destination parent does not exist: "${n}"`);return{basename:o,existingNodeId:null,parentId:c}}function Nn(e,t,n,r){if(n===`skip`)return`skip`;if(n===`error`)throw Error(`Destination already exists: "${W(e,t)}"`);let i=K(e,t);if(Ve(i)!==r)throw Error(`replace collision requires the same source and destination kinds`);if(N(i)&&G(e,t).childIds.length>0)throw Error(`replace collision does not support non-empty directories`);let a=i.parentId,o=i.nameId;return Pn(e,t),On(e,a,t,o),Fn(e,a),_n(e,a),`handled`}function Pn(e,t){let n=[],r=[{nodeId:t,visitedChildren:!1}];for(;r.length>0;){let t=r.pop();if(t==null)break;let i=K(e,t.nodeId);if(t.visitedChildren||!N(i)){N(i)&&e.snapshot.directories.delete(t.nodeId),Ue(i,4),e.pathCacheByNodeId.delete(t.nodeId),e.collapsedDirectoryIds.delete(t.nodeId)&&(e.hasCollapsedDirectoryOverrides=e.collapsedDirectoryIds.size>0),e.expandedDirectoryIds.delete(t.nodeId),Lt(e,t.nodeId),e.activeNodeCount--,n.push(t.nodeId);continue}r.push({nodeId:t.nodeId,visitedChildren:!0});let a=G(e,t.nodeId);for(let e=a.childIds.length-1;e>=0;e--){let t=a.childIds[e];t!=null&&r.push({nodeId:t,visitedChildren:!1})}}return n}function Fn(e,t){let n=t;for(;n!=null;){let t=K(e,n);if(!N(t)||P(t,2)||G(e,n).childIds.length>0)return;Ue(t,1),n=t.parentId===n?null:t.parentId}}function In(e,t){let n=e.snapshot.rootId;for(let r of t){let t=e.snapshot.segmentTable.idByValue.get(r);if(t==null)break;let i=Ee(e.snapshot.nodes,G(e,n)).get(t);if(i==null||!N(K(e,i)))break;n=i}return n}function Ln(e,t){let n=Bn(e,t);if(n==null)return null;let r=ln(e,n),i=K(e,r),a=n===r?null:un(e,n).map(t=>W(e,t));return JSON.stringify({flattenedSegmentPaths:a,hasChildren:G(e,r).childIds.length>0,path:W(e,r),terminalKind:Ve(i)})}function Rn(e,t){return zn([e],[t])}function zn(e,t){for(let n=0;n<e.length;n+=1){let r=e[n],i=t[n];if(r==null||i==null||r!==i)return!0}return!1}function Bn(e,t){let n=t;for(;n!=null;){let t=K(e,n);if(!N(t)||P(t,2))return null;if(!H(e,n,t))return n;n=t.parentId}return null}function Vn(e,t){let n=K(e,t);if(We(n,(t===e.snapshot.rootId?-1:Be(K(e,n.parentId)))+1),!N(n))return;let r=G(e,t);for(let t of r.childIds)Vn(e,t)}function Hn(e,t,n){let r=n;for(;r!=null;){if(r===t)return!0;let n=K(e,r);if(r===e.snapshot.rootId)return!1;r=n.parentId}return!1}function Un(e,t,n=K(e,t),r=!1){let i=e.instrumentation;i==null?Gn(e,t,n,r):F(i,`store.recomputeNodeCounts`,()=>Gn(e,t,n,r))}function Wn(e,t){let n=t;for(;n!=null;){let t=K(e,n),r=t.subtreeNodeCount,i=t.visibleSubtreeCount;if(Un(e,n,t),n===e.snapshot.rootId)return;let a=t.subtreeNodeCount-r,o=t.visibleSubtreeCount-i,s=t.parentId;(a!==0||o!==0)&&je(G(e,s),n,a,o),n=s}}function Gn(e,t,n,r){if(!N(n)){n.subtreeNodeCount=1,n.visibleSubtreeCount=1;return}let i=G(e,t);if(r){let t=e.instrumentation;t==null?Ae(e.snapshot.nodes,i):F(t,`store.recomputeNodeCounts.rebuildChildAggregates`,()=>Ae(e.snapshot.nodes,i))}let a=1+i.totalChildSubtreeNodeCount,o=i.totalChildVisibleSubtreeCount;n.subtreeNodeCount=a,n.visibleSubtreeCount=P(n,2)?o:cn(e,t)==null?H(e,t,n)?1+o:1:o}function Kn(e,t,n){let r=W(e,t);return r.length===0?n:`${r}${n}`}function qn(e){return e!=null&&!P(e,4)}function Jn(e,t){let n=e.snapshot.nodes[t];return!qn(n)||!N(n)||P(n,2)?null:n}function Yn(e){let t=0;for(let[n,r]of e.pathCacheByNodeId)r.version===e.pathCacheVersion&&qn(e.snapshot.nodes[n])&&(t+=1);return t}function Xn(e){return Math.max(0,e.valueById.length-1)}function Zn(e){return{activeNodeCount:e.activeNodeCount,cachedPathEntryCount:Yn(e),loadInfoEntryCount:e.directoryLoadInfoById.size,segmentCount:Xn(e.snapshot.segmentTable),totalNodeSlotCount:Math.max(0,e.snapshot.nodes.length-1)}}function Qn(e,t,n,r){return{activeNodeCountAfter:r.activeNodeCount,activeNodeCountBefore:n.activeNodeCount,cachedPathEntryCountAfter:r.cachedPathEntryCount,cachedPathEntryCountBefore:n.cachedPathEntryCount,idsPreserved:t,loadInfoEntryCountAfter:r.loadInfoEntryCount,loadInfoEntryCountBefore:n.loadInfoEntryCount,mode:e,reclaimedCachedPathEntryCount:n.cachedPathEntryCount-r.cachedPathEntryCount,reclaimedLoadInfoEntryCount:n.loadInfoEntryCount-r.loadInfoEntryCount,reclaimedNodeSlotCount:n.totalNodeSlotCount-r.totalNodeSlotCount,reclaimedSegmentCount:n.segmentCount-r.segmentCount,segmentCountAfter:r.segmentCount,segmentCountBefore:n.segmentCount,totalNodeSlotCountAfter:r.totalNodeSlotCount,totalNodeSlotCountBefore:n.totalNodeSlotCount}}function $n(e){let t=[],n=[];for(let n of e.collapsedDirectoryIds)Jn(e,n)!=null&&t.push(W(e,n));for(let t of e.expandedDirectoryIds)Jn(e,t)!=null&&n.push(W(e,t));return{collapsedPaths:t,expandedPaths:n}}function er(e){let t=[];for(let[n,r]of e.directoryLoadInfoById)Jn(e,n)!=null&&jt(e,n)!==`loaded`&&t.push({info:{activeAttemptId:null,errorMessage:r.errorMessage,nextAttemptId:r.nextAttemptId,state:r.state},path:W(e,n)});return t}function tr(e,t){e.collapsedDirectoryIds.clear(),e.hasCollapsedDirectoryOverrides=!1,e.expandedDirectoryIds.clear();for(let n of t.expandedPaths){let t=bn(e,n);t!=null&&kt(e,t,!0,K(e,t))}for(let n of t.collapsedPaths){let t=bn(e,n);t!=null&&kt(e,t,!1,K(e,t))}}function nr(e,t){e.directoryLoadInfoById.clear();for(let n of t){let t=bn(e,n.path);t!=null&&Jn(e,t)!=null&&e.directoryLoadInfoById.set(t,{activeAttemptId:null,errorMessage:n.info.errorMessage,nextAttemptId:n.info.nextAttemptId,state:n.info.state})}}function rr(e){e.pathCacheVersion+=1,e.pathCacheByNodeId.clear(),e.pathCacheByNodeId.set(e.snapshot.rootId,{path:``,version:e.pathCacheVersion})}function ir(e){let t=e.snapshot.segmentTable,n=ut();for(let r of e.snapshot.nodes)qn(r)&&(r.nameId=P(r,2)?0:dt(n,L(t,r.nameId)));e.snapshot.segmentTable=n}function ar(e){for(let[t,n]of e.snapshot.directories){let r=e.snapshot.nodes[t];if(!qn(r)||!N(r)){e.snapshot.directories.delete(t);continue}let i=n.childIds.filter(n=>{let r=e.snapshot.nodes[n];return qn(r)&&r.parentId===t});n.childIds=i,n.childIdByNameId=new Map(i.map(t=>[K(e,t).nameId,t])),n.childPositionById=new Map(i.map((e,t)=>[e,t])),Ae(e.snapshot.nodes,n)}}function or(e){let t=e.snapshot.nodes.length-1;for(;t>e.snapshot.rootId&&!qn(e.snapshot.nodes[t]);)--t;e.snapshot.nodes.length=t+1}function sr(e){let t=$n(e),n=er(e);F(e.instrumentation,`store.cleanup.stable.clearPathCaches`,()=>rr(e)),F(e.instrumentation,`store.cleanup.stable.rebuildSegmentTable`,()=>ir(e)),F(e.instrumentation,`store.cleanup.stable.rebuildDirectoryIndexes`,()=>ar(e)),F(e.instrumentation,`store.cleanup.stable.trimTrailingRemovedNodeSlots`,()=>or(e)),F(e.instrumentation,`store.cleanup.stable.restoreExpansionOverrides`,()=>tr(e,t)),F(e.instrumentation,`store.cleanup.stable.restoreDirectoryLoadInfos`,()=>nr(e,n)),F(e.instrumentation,`store.cleanup.stable.recomputeCounts`,()=>vn(e,e.snapshot.rootId))}function cr(e){let t=$n(e),n=er(e),r=F(e.instrumentation,`store.cleanup.aggressive.listPaths`,()=>dn(e)),i=Ke({...e.snapshot.options},e.instrumentation),a=F(e.instrumentation,`store.cleanup.aggressive.rebuildSnapshot`,()=>{let e=new Tt(i);return e.appendPaths(r),e.finish()});e.snapshot=a,e.activeNodeCount=a.nodes.length-1,e.pathCacheByNodeId=new Map([[a.rootId,{path:``,version:0}]]),e.pathCacheVersion=0,F(e.instrumentation,`store.cleanup.aggressive.restoreExpansionOverrides`,()=>tr(e,t)),F(e.instrumentation,`store.cleanup.aggressive.restoreDirectoryLoadInfos`,()=>nr(e,n)),F(e.instrumentation,`store.cleanup.aggressive.recomputeCounts`,()=>vn(e,e.snapshot.rootId))}function lr(e){for(let t of e.directoryLoadInfoById.values())if(t.state===`loading`&&t.activeAttemptId!=null)return!0;return!1}function ur(e,t){let n=Zn(e);t===`stable`?F(e.instrumentation,`store.cleanup.stable`,()=>sr(e)):F(e.instrumentation,`store.cleanup.aggressive`,()=>cr(e));let r=Zn(e);return Qn(t,t===`stable`,n,r)}var dr=64;function fr(e,t){let n=t+2;if(n<=e.length)return e;let r=e.length;for(;r<n;)r*=2;let i=new Int32Array(r);return i.fill(-1),i.set(e),i}function q(e){return K(e,e.snapshot.rootId).visibleSubtreeCount}function pr(e,t,n,r){let i=K(e,t.terminalNodeId),a=Math.max(1,i.visibleSubtreeCount);return Math.min(r-1,n+a-1)}function mr(e,t,n,r){return{ancestorPaths:r,index:t.index,posInSet:t.posInSet,row:Nr(e,t.cursor),setSize:t.setSize,subtreeEndIndex:pr(e,t.cursor,t.index,n)}}function hr(e,t,n,r,i,a){let o=G(e,t),{childIndex:s,childVisibleIndex:c,localVisibleIndex:l}=Me(e.snapshot.nodes,o,n),u=o.childIds[s];if(u==null)throw Error(`Visible index ${String(n)} is out of range`);return gr(e,u,l,r+c,i+1,s,o.childIds.length,a)}function gr(e,t,n,r,i,a,o,s){if(!N(K(e,t))){if(n===0)return{ancestors:s,cursor:{headNodeId:t,terminalNodeId:t,visibleDepth:i},index:r,posInSet:a,setSize:o};throw Error(`Visible index ${String(n)} is out of range for file`)}let c=Dr(e,t,i);if(n===0)return{ancestors:s,cursor:c,index:r,posInSet:a,setSize:o};let l=K(e,c.terminalNodeId);if(!N(l)||!H(e,c.terminalNodeId,l))throw Error(`Visible index ${String(n)} is out of range for collapsed directory`);return hr(e,c.terminalNodeId,n-1,r+1,c.visibleDepth,[...s,{cursor:c,index:r,posInSet:a,setSize:o}])}function _r(e,t){let n=q(e);if(t<0||t>=n)return null;let r=hr(e,e.snapshot.rootId,t,0,-1,[]),i=r.ancestors.map(t=>W(e,t.cursor.terminalNodeId)),a=null;return{ancestorPaths:i,get ancestorRows(){if(a!=null)return a;let t=[],i=[];for(let a of r.ancestors){let r=mr(e,a,n,[...i]);t.push(r),i.push(r.row.path)}return a=t,a},index:r.index,posInSet:r.posInSet,row:Nr(e,r.cursor),setSize:r.setSize,subtreeEndIndex:pr(e,r.cursor,r.index,n)}}function vr(e,t,n){let r=e.instrumentation,i=q(e);if(i<=0||n<t)return[];let a=Math.max(0,Math.min(t,i-1)),o=Math.max(a,Math.min(n,i-1));if(r==null){if(a===0)return Mr(e,o+1);let t=[],n=wr(e,a);for(let r=a;r<=o&&n!=null;r++){let r=Nr(e,n);t.push(r),n=kr(e,n)}return t}let s=[],c=0,l=0,u=F(r,`store.getVisibleSlice.selectFirstRow`,()=>wr(e,a));for(let t=a;t<=o&&u!=null;t++){let t=F(r,`store.getVisibleSlice.materializeRow`,()=>Nr(e,u));s.push(t),t.isFlattened&&(c++,l+=t.flattenedSegments?.length??0),u=F(r,`store.getVisibleSlice.advanceCursor`,()=>kr(e,u))}return Je(r,`workload.visibleRowsRead`,s.length),Je(r,`workload.flattenedRowsRead`,c),Je(r,`workload.flattenedSegmentsRead`,l),s}function yr(e,t=q(e)){let n=e.instrumentation;return n==null?jr(e,t):F(n,`store.getVisibleTreeProjection`,()=>jr(e,t))}function br(e){return Ar(yr(e))}function xr(e,t){let n=bn(e,t);if(n==null||n===e.snapshot.rootId||N(K(e,n))&&ln(e,n)!==n)return null;let r=0,i=n,{nodes:a,rootId:o}=e.snapshot;for(;i!==o;){let t=K(e,i).parentId,n=G(e,t),s=De(n).get(i);if(s==null)throw Error(`Child ${String(i)} was not found in its parent index`);if(r+=Ne(a,n,s),t!==o){let n=K(e,t),a=cn(e,t);if(!H(e,t,n)&&a!==i)return null;ln(e,t)===t&&(r+=1)}i=t}return r}function Sr(e,t){let n=bn(e,t);if(n==null)throw Error(`Path does not exist: "${t}"`);let r=K(e,n);if(!N(r))throw Error(`Path is not a directory: "${t}"`);return H(e,n,r)?null:(kt(e,n,!0,r),_n(e,n),Ht({affectedAncestorIds:yn(e,n),affectedNodeIds:[n],path:t,projectionChanged:!0}))}function Cr(e,t){let n=bn(e,t);if(n==null)throw Error(`Path does not exist: "${t}"`);let r=K(e,n);if(!N(r))throw Error(`Path is not a directory: "${t}"`);return H(e,n,r)?(kt(e,n,!1,r),_n(e,n),Ut({affectedAncestorIds:yn(e,n),affectedNodeIds:[n],path:t,projectionChanged:!0})):null}function wr(e,t){return t<0||t>=q(e)?null:Tr(e,e.snapshot.rootId,t,-1)}function Tr(e,t,n,r){let i=G(e,t),a=e.instrumentation,{childIndex:o,localVisibleIndex:s}=a==null?Me(e.snapshot.nodes,i,n):F(a,`store.getVisibleSlice.selectChildIndex`,()=>Me(e.snapshot.nodes,i,n)),c=i.childIds[o];if(c!=null)return Er(e,c,s,r+1);throw Error(`Visible index ${String(n)} is out of range`)}function Er(e,t,n,r){if(!N(K(e,t))){if(n===0)return{headNodeId:t,terminalNodeId:t,visibleDepth:r};throw Error(`Visible index ${String(n)} is out of range for file`)}let i=Dr(e,t,r);if(n===0)return i;let a=K(e,i.terminalNodeId);if(!N(a)||!H(e,i.terminalNodeId,a))throw Error(`Visible index ${String(n)} is out of range for collapsed directory`);return Tr(e,i.terminalNodeId,n-1,i.visibleDepth)}function Dr(e,t,n){return N(K(e,t))?e.instrumentation==null?{headNodeId:t,terminalNodeId:ln(e,t),visibleDepth:n}:{headNodeId:t,terminalNodeId:F(e.instrumentation,`store.getVisibleSlice.flatten.resolveTerminalDirectory`,()=>ln(e,t)),visibleDepth:n}:{headNodeId:t,terminalNodeId:t,visibleDepth:n}}function Or(e,t){let n=K(e,t);if(!N(n))return!0;let r=n.parentId;return r===e.snapshot.rootId||cn(e,r)!==t}function kr(e,t){let n=K(e,t.terminalNodeId);if(N(n)){let r=G(e,t.terminalNodeId);if(H(e,t.terminalNodeId,n)&&r.childIds.length>0){let n=r.childIds[0];return n==null?null:Er(e,n,0,t.visibleDepth+1)}}let r=t.terminalNodeId,i=t.visibleDepth;for(;;){let t=K(e,r);if(r===e.snapshot.rootId)return null;let n=t.parentId,a=G(e,n),o=De(a).get(r)??-1;if(o<0)throw Error(`Child ${String(r)} was not found in its parent index`);let s=a.childIds[o+1]??null;if(s!=null)return Er(e,s,0,i);Or(e,r)&&i--,r=n}}function Ar(e){let t=e.paths.length,n=Array(t);for(let r=0;r<t;r+=1){let t=e.getParentIndex(r);n[r]={index:r,parentPath:t>=0?e.paths[t]??null:null,path:e.paths[r]??``,posInSet:e.posInSetByIndex[r]??0,setSize:e.setSizeByIndex[r]??0}}return{getParentIndex:e.getParentIndex,rows:n,get visibleIndexByPath(){return e.visibleIndexByPath}}}function jr(e,t){let n=Array(t),r=new Int32Array(t),i=new Int32Array(t),a=new Int32Array(t),o=new Int32Array(dr);o.fill(-1);let s=0,{nodes:c,directories:l,segmentTable:u}=e.snapshot,d=[[l.get(e.snapshot.rootId),0,-1,``]],f=e.snapshot.options.flattenEmptyDirectories,p=e.pathCacheByNodeId,m=e.pathCacheVersion,h=u.valueById;for(;d.length>0&&s<t;){let t=d[d.length-1],u=t[0];if(t[1]>=u.childIds.length){d.pop();continue}let g=t[1],_=u.childIds[t[1]++],v=c[_],y=t[2]+1,b=t[3];o=fr(o,y);let x,S=_;if(N(v))S=f?ln(e,_):_,x=S===_?`${b}${h[v.nameId]}/`:W(e,S);else{let e=p.get(_);x=e!=null&&e.version===m?e.path:`${b}${h[v.nameId]}`}let C=o[y];r[s]=C,n[s]=x,i[s]=g,a[s]=u.childIds.length,o[y+1]=s,s+=1;let w=c[S];w!=null&&N(w)&&H(e,S,w)&&d.push([l.get(S),0,y,x])}s<t&&(n.length=s);let g=r.subarray(0,s),_=i.subarray(0,s),v=a.subarray(0,s),y=null;return{getParentIndex(e){return e<0||e>=s?-1:g[e]??-1},paths:n,posInSetByIndex:_,setSizeByIndex:v,get visibleIndexByPath(){if(y==null){y=new Map;for(let e=0;e<s;e+=1)y.set(n[e]??``,e)}return y}}}function Mr(e,t){let n=Array(t),r=0,{nodes:i,directories:a,segmentTable:o}=e.snapshot,s=[[a.get(e.snapshot.rootId),0,-1]],c=o.valueById,l=e.snapshot.options.flattenEmptyDirectories,u=e.pathCacheByNodeId,d=e.pathCacheVersion;for(;s.length>0&&r<t;){let t=s[s.length-1],o=t[0];if(t[1]>=o.childIds.length){s.pop();continue}let f=o.childIds[t[1]++],p=i[f],m=t[2]+1;if(!N(p)){let t=u.get(f);n[r++]={depth:m,flattenedSegments:void 0,hasChildren:!1,id:f,isExpanded:!1,isFlattened:!1,isLoading:!1,kind:`file`,loadState:void 0,name:c[p.nameId],path:t!=null&&t.version===d?t.path:W(e,f)};continue}let h=l?ln(e,f):f,g={headNodeId:f,terminalNodeId:h,visibleDepth:m};n[r++]=Nr(e,g);let _=i[h];_!=null&&N(_)&&H(e,h,_)&&s.push([a.get(h),0,m])}return r<t&&(n.length=r),n}function Nr(e,t){let n=K(e,t.terminalNodeId),r=N(n)?Pr(e,t):null,i=W(e,t.terminalNodeId),a=L(e.snapshot.segmentTable,n.nameId),o=N(n)&&G(e,t.terminalNodeId).childIds.length>0,s=t.headNodeId!==t.terminalNodeId,c=e.instrumentation,l=s?c==null?un(e,t.headNodeId).map(n=>{let r=K(e,n);return{isTerminal:n===t.terminalNodeId,name:L(e.snapshot.segmentTable,r.nameId),nodeId:n,path:W(e,n)}}):F(c,`store.getVisibleSlice.flatten.collectSegments`,()=>un(e,t.headNodeId).map(n=>{let r=K(e,n);return{isTerminal:n===t.terminalNodeId,name:L(e.snapshot.segmentTable,r.nameId),nodeId:n,path:W(e,n)}})):void 0;return{depth:t.visibleDepth,flattenedSegments:l,hasChildren:o,id:t.terminalNodeId,isExpanded:N(n)&&H(e,t.terminalNodeId,n),isFlattened:s,isLoading:r===`loading`,kind:N(n)?`directory`:`file`,loadState:r==null||r===`loaded`?void 0:r,name:a,path:i}}function Pr(e,t){if(t.headNodeId===t.terminalNodeId)return jt(e,t.terminalNodeId);let n=un(e,t.headNodeId),r=!1,i=!1;for(let t of n){let n=jt(e,t);if(n===`loading`)return`loading`;n===`error`?i=!0:n===`unloaded`&&(r=!0)}return i?`error`:r?`unloaded`:`loaded`}var Fr=8;function Ir(e){let{nodes:t,directories:n,rootId:r,options:i}=e,a=t.length,o=new Int32Array(a),s=new Int32Array(a),c=new Int32Array(a),l=new Int32Array(a),u=new Int32Array(a),d=new Int32Array(a),f=new Int32Array(a);for(let e=0;e<a;e+=1){let n=t[e];n!=null&&(o[e]=n.parentId,s[e]=n.nameId,c[e]=n.depthAndFlags,l[e]=n.subtreeNodeCount,u[e]=n.visibleSubtreeCount)}let p=0;for(let e of n.values())p+=e.childIds.length;let m=new Int32Array(p),h=0;for(let[e,t]of n){let n=t.childIds;d[e]=h,f[e]=n.length;for(let e=0;e<n.length;e+=1)m[h]=n[e],h+=1}return{nodeCount:a,rootId:r,flattenEmptyDirectories:i.flattenEmptyDirectories===!0,parentId:o,nameId:s,depthAndFlags:c,subtreeNodeCount:l,visibleSubtreeCount:u,childStart:d,childCount:f,childIdsFlat:m}}function Lr(e){let{nodeCount:t,rootId:n,flattenEmptyDirectories:r,depthAndFlags:i,subtreeNodeCount:a,visibleSubtreeCount:o,childStart:s,childCount:c,childIdsFlat:l}=e;for(let e=t-1;e>=1;--e){if((i[e]&Fr)===0)continue;let t=s[e],n=c[e],u=0,d=0;for(let e=0;e<n;e+=1){let n=l[t+e];u+=a[n],d+=o[n]}a[e]=1+u;let f;f=r&&n===1?(i[l[t]]&Fr)===0?1+d:d:1+d,o[e]=f}let u=s[n],d=c[n],f=0,p=0;for(let e=0;e<d;e+=1){let t=l[u+e];f+=a[t],p+=o[t]}a[n]=1+f,o[n]=p}function Rr(e){let{directories:t,nodes:n,options:r,rootId:i,presortedDirectoryNodeIds:a}=e.snapshot,o=r.flattenEmptyDirectories===!0,s=e=>{let r=n[e];if(r==null||!N(r))return;let i=t.get(e);if(i==null)throw Error(`Unknown directory child index for node ${String(e)}`);let a=i.childIds,s=a.length,c=0,l=0;for(let e=0;e<s;e++){let t=a[e];if(t==null)continue;let r=n[t];c+=r.subtreeNodeCount,l+=r.visibleSubtreeCount}i.totalChildSubtreeNodeCount=c,i.totalChildVisibleSubtreeCount=l,s>=128&&Pe(n,i),r.subtreeNodeCount=1+c;let u;if(o&&s===1){let e=n[a[0]];u=e!=null&&N(e)?l:1+l}else u=1+l;r.visibleSubtreeCount=u};if(a!=null)for(let e=a.length-1;e>=0;e--)s(a[e]);else for(let e=n.length-1;e>=1;e--)s(e);let c=n[i],l=t.get(i);if(c==null||l==null)return;let u=l.childIds,d=0,f=0;for(let e=0;e<u.length;e++){let t=u[e];if(t==null)continue;let r=n[t];d+=r.subtreeNodeCount,f+=r.visibleSubtreeCount}l.totalChildSubtreeNodeCount=d,l.totalChildVisibleSubtreeCount=f,Pe(n,l),c.subtreeNodeCount=1+d,c.visibleSubtreeCount=f}function zr(e){let{directories:t,nodes:n,rootId:r}=e.snapshot,i=Ir(e.snapshot);Lr(i);let a=i.subtreeNodeCount,o=i.visibleSubtreeCount;for(let e=0;e<n.length;e+=1){let t=n[e];t!=null&&(t.subtreeNodeCount=a[e],t.visibleSubtreeCount=o[e])}for(let[e,i]of t){let t=i.childIds,a=t.length,o=0,s=0;for(let e=0;e<a;e++){let r=t[e];if(r==null)continue;let i=n[r];o+=i.subtreeNodeCount,s+=i.visibleSubtreeCount}i.totalChildSubtreeNodeCount=o,i.totalChildVisibleSubtreeCount=s,(e===r||a>=128)&&Pe(n,i)}}function Br(e){return e.initialExpansion===`open`&&(e.initialExpandedPaths==null||e.initialExpandedPaths.length===0)}var Vr=class e{#e;constructor(e={}){let t=qe(e),n=F(t,`store.builder.create`,()=>new Tt(e));if(e.preparedInput!=null){let t=Ct(e.preparedInput);t==null?n.appendPreparedPaths(St(e.preparedInput),!1):n.appendPresortedPaths(t,wt(e.preparedInput))}else{let r=e.paths??[];e.presorted===!0?n.appendPaths(r):n.appendPreparedPaths(F(t,`store.preparePathEntries`,()=>B(r,e)))}let r=F(t,`store.builder.finish`,()=>n.finish({skipSubtreeCountPass:!0})),i=F(t,`store.state.detectAllDirectoriesExpanded`,()=>(e.initialExpansion??`closed`)===`closed`&&n.didMatchAllInitialExpandedPaths());this.#e=F(t,`store.state.create`,()=>V(r,i?`open`:e.initialExpansion??`closed`,t)),i&&(this.#e.collapseNewDirectoriesByDefault=!0);let a=i?this.#e.snapshot.directories.size-1:F(t,`store.state.initializeExpandedPaths`,()=>this.initializeExpandedPaths(e.initialExpandedPaths));i||Br(e)||(e.initialExpansion??`closed`)===`closed`&&a===this.#e.snapshot.directories.size-1||(e.initialExpandedPaths?.length??0)>0&&F(t,`store.state.checkAllDirectoriesExpanded`,()=>this.hasAllDirectoriesExpanded())?e.useSoaCountSweep===!0?F(t,`store.state.initializeOpenVisibleCountsViaSoa`,()=>zr(this.#e)):F(t,`store.state.initializeOpenVisibleCounts`,()=>Rr(this.#e)):F(t,`store.state.recomputeCounts`,()=>vn(this.#e,this.#e.snapshot.rootId))}static preparePaths(e,t={}){return yt(e,t)}static prepareInput(e,t={}){return bt(e,t)}static preparePresortedInput(e){return xt(e)}list(e){return F(this.#e.instrumentation,`store.list`,()=>dn(this.#e,e))}add(e){F(this.#e.instrumentation,`store.add`,()=>{let t=q(this.#e);Zt(this.#e,U(this.#e,t,fn(this.#e,e)))})}remove(e,t={}){F(this.#e.instrumentation,`store.remove`,()=>{let n=q(this.#e);Zt(this.#e,U(this.#e,n,pn(this.#e,e,t)))})}move(e,t,n={}){F(this.#e.instrumentation,`store.move`,()=>{let r=q(this.#e),i=mn(this.#e,e,t,n);i!=null&&Zt(this.#e,U(this.#e,r,i))})}batch(e){Xt(this.#e,()=>{if(typeof e==`function`)e(this);else for(let t of e)switch(t.type){case`add`:this.add(t.path);break;case`remove`:this.remove(t.path,{recursive:t.recursive});break;case`move`:this.move(t.from,t.to,{collision:t.collision})}})}getVisibleCount(){return F(this.#e.instrumentation,`store.getVisibleCount`,()=>q(this.#e))}getVisibleSlice(e,t){return F(this.#e.instrumentation,`store.getVisibleSlice`,()=>vr(this.#e,e,t))}getVisibleRowContext(e){return F(this.#e.instrumentation,`store.getVisibleRowContext`,()=>_r(this.#e,e))}getVisibleTreeProjection(){return br(this.#e)}getVisibleTreeProjectionData(e){return yr(this.#e,e)}getVisibleIndex(e){return F(this.#e.instrumentation,`store.getVisibleIndex`,()=>xr(this.#e,e))}getPathInfo(e){return F(this.#e.instrumentation,`store.getPathInfo`,()=>{let t=bn(this.#e,e);if(t==null)return null;let n=K(this.#e,t);return{depth:Be(n),kind:N(n)?`directory`:`file`,path:W(this.#e,t)}})}isExpanded(e){return F(this.#e.instrumentation,`store.isExpanded`,()=>{let t=this.requireDirectoryNodeId(e),n=K(this.#e,t);return H(this.#e,t,n)})}expand(e){F(this.#e.instrumentation,`store.expand`,()=>{let t=q(this.#e),n=Sr(this.#e,e);n!=null&&Zt(this.#e,U(this.#e,t,n))})}collapse(e){F(this.#e.instrumentation,`store.collapse`,()=>{let t=q(this.#e),n=Cr(this.#e,e);n!=null&&Zt(this.#e,U(this.#e,t,n))})}on(e,t){return Rt(this.#e,e,t)}getDirectoryLoadState(e){let t=this.requireDirectoryNodeId(e);return jt(this.#e,t)}markDirectoryUnloaded(e){F(this.#e.instrumentation,`store.markDirectoryUnloaded`,()=>{let t=this.requireDirectoryNodeId(e);if(G(this.#e,t).childIds.length>0)throw Error(`Cannot mark a directory with known children as unloaded: "${e}"`);let n=q(this.#e);Nt(this.#e,t),Zt(this.#e,U(this.#e,n,Wt({affectedAncestorIds:yn(this.#e,t),affectedNodeIds:[t],path:e,projectionChanged:this.isDirectoryProjectionVisible(t)})))})}beginChildLoad(e){return F(this.#e.instrumentation,`store.beginChildLoad`,()=>{let t=this.requireDirectoryNodeId(e),n=q(this.#e),r=Mt(this.#e,t);return Zt(this.#e,U(this.#e,n,Gt({affectedAncestorIds:yn(this.#e,t),affectedNodeIds:[t],attemptId:r.attemptId,path:e,projectionChanged:this.isDirectoryProjectionVisible(t),reused:r.reused}))),r})}applyChildPatch(e,t){return F(this.#e.instrumentation,`store.applyChildPatch`,()=>{let n=this.resolveActiveDirectoryNodeId(e.nodeId);if(n==null||jt(this.#e,n)!==`loading`||!Ft(this.#e,n,e.attemptId))return!1;let r=W(this.#e,n);this.validateChildPatch(r,t);let i=q(this.#e),a=[];for(let e of t.operations){Hr(r,e);let t=q(this.#e);switch(e.type){case`add`:a.push(U(this.#e,t,fn(this.#e,e.path)));break;case`remove`:a.push(U(this.#e,t,pn(this.#e,e.path,{recursive:e.recursive})));break;case`move`:{let n=mn(this.#e,e.from,e.to,{collision:e.collision});n!=null&&a.push(U(this.#e,t,n));break}}}let o=a.some(e=>e.projectionChanged)||this.isDirectoryProjectionVisible(n);return Zt(this.#e,U(this.#e,i,Kt({affectedAncestorIds:yn(this.#e,n),affectedNodeIds:[n],attemptId:e.attemptId,childEvents:a,path:W(this.#e,n),projectionChanged:o}))),!0})}completeChildLoad(e){return F(this.#e.instrumentation,`store.completeChildLoad`,()=>{let t=this.resolveActiveDirectoryNodeId(e.nodeId);if(t==null)return!1;let n=q(this.#e),r=Pt(this.#e,t,e.attemptId);return Zt(this.#e,U(this.#e,n,qt({affectedAncestorIds:yn(this.#e,t),affectedNodeIds:[t],attemptId:e.attemptId,path:W(this.#e,t),projectionChanged:this.isDirectoryProjectionVisible(t),stale:!r}))),r})}failChildLoad(e,t){return F(this.#e.instrumentation,`store.failChildLoad`,()=>{let n=this.resolveActiveDirectoryNodeId(e.nodeId);if(n==null)return!1;let r=q(this.#e),i=It(this.#e,n,e.attemptId,t);return Zt(this.#e,U(this.#e,r,Jt({affectedAncestorIds:yn(this.#e,n),affectedNodeIds:[n],attemptId:e.attemptId,errorMessage:t,path:W(this.#e,n),projectionChanged:this.isDirectoryProjectionVisible(n),stale:!i}))),i})}cleanup(e={}){return F(this.#e.instrumentation,`store.cleanup`,()=>{if(this.#e.transactionStack.length>0)throw Error(`Cleanup cannot run during an open batch or transaction.`);if(lr(this.#e))throw Error(`Cleanup cannot run while directory loads are active.`);let t=q(this.#e),n=ur(this.#e,e.mode??`stable`);return Zt(this.#e,U(this.#e,t,Yt({...n,affectedAncestorIds:[],affectedNodeIds:[],projectionChanged:n.idsPreserved===!1}))),n})}getNodeCount(){return this.#e.activeNodeCount}initializeExpandedPaths(e){if(e==null||e.length===0)return 0;let t=0,n=[],r=[],i=0,a=null,o=this.#e.snapshot.segmentTable,s=o.valueById,c=this.#e.snapshot.nodes,l=new Map;for(let u of e){a!=null&&u<a&&(a=null,i=0,n.length=0,r.length=0);let e=u.length>0&&u.charCodeAt(u.length-1)===47?u.length-1:u.length;if(e===0){a=u,i=e,n.length=0,r.length=0;continue}let d=0,f=0;if(a!=null){let t=Math.min(e,i),n=!0;for(let e=0;e<t;e+=1){let t=u.charCodeAt(e);if(t!==a.charCodeAt(e)){n=!1;break}t===47&&(d+=1,f=e+1)}n&&(t===i&&e>t&&u.charCodeAt(t)===47?(d+=1,f=t+1):t===e&&i>t&&a.charCodeAt(t)===47&&(d+=1,f=e+1)),d=Math.min(d,r.length)}let p=d===0?this.#e.snapshot.rootId:r[d-1]??this.#e.snapshot.rootId,m=d,h=!0,g=f;for(;g<=e;){let t=u.indexOf(`/`,g),i=t===-1||t>e?e:t,a=u.slice(g,i),f=G(this.#e,p).childIds,_=m===d?n[m]??0:0,v=_,y,b=l.get(a)??Ze(a);l.set(a,b);let x=(e,t)=>{for(v=e;v<t;v+=1){let e=f[v],t=c[e],n=s[t.nameId];if(n===a)return y=e,!0;let r=$e(at(o,t.nameId),b);if(r>0||r===0&&n>a)return!1}return!1};if(!x(_,f.length)&&_>0&&x(0,_),y===void 0||!N(K(this.#e,y))){h=!1;break}if(n[m]=v,r[m]=y,p=y,m+=1,i===e)break;g=i+1}if(a=u,i=e,n.length=m,r.length=m,!h)a=null,i=0,n.length=0,r.length=0;else for(let e=d;e<m;e+=1){let n=r[e];if(n==null)continue;let i=K(this.#e,n);H(this.#e,n,i)||(kt(this.#e,n,!0,i),t+=1)}}return t}hasAllDirectoriesExpanded(){for(let e of this.#e.snapshot.directories.keys()){if(e===this.#e.snapshot.rootId)continue;let t=K(this.#e,e);if(!H(this.#e,e,t))return!1}return!0}requireDirectoryNodeId(e){let t=bn(this.#e,e);if(t==null)throw Error(`Path does not exist: "${e}"`);if(!N(K(this.#e,t)))throw Error(`Path is not a directory: "${e}"`);return t}resolveActiveDirectoryNodeId(e){try{if(!N(K(this.#e,e)))throw Error(`Node is not a directory: ${String(e)}`);return e}catch{return null}}isDirectoryProjectionVisible(e){let t=e;for(;t!==this.#e.snapshot.rootId;){let e=K(this.#e,t).parentId;if(e!==this.#e.snapshot.rootId){let n=K(this.#e,e),r=cn(this.#e,e);if(!H(this.#e,e,n)&&r!==t)return!1}t=e}return!0}validateChildPatch(t,n){new e({paths:this.list(t),presorted:!0,sort:this.#e.snapshot.options.sort}).batch(n.operations)}};function Hr(e,t){switch(t.type){case`add`:case`remove`:if(!t.path.startsWith(e)||t.path===e)throw Error(`Child patch operation must stay within ${e}: "${t.path}"`);break;case`move`:if(!t.from.startsWith(e)||!t.to.startsWith(e)||t.from===e||t.to===e)throw Error(`Child patch move must stay within ${e}: "${t.from}" -> "${t.to}"`)}}var Ur=e=>e.startsWith(`f::`)?e.slice(3):e;function Wr(e){let t=e.lastIndexOf(`/`);return t<0?{parentPath:``,baseName:e}:{parentPath:e.slice(0,t),baseName:e.slice(t+1)}}function Gr(e,t){return e===``?t:`${e}/${t}`}function Kr({files:e,path:t,isFolder:n,nextBasename:r}){let i=Ur(t),a=r.trim();if(a.length===0)return{error:`Name cannot be empty.`};if(a.includes(`/`))return{error:`Name cannot include "/".`};let{parentPath:o,baseName:s}=Wr(i);if(a===s)return{nextFiles:e,sourcePath:i,destinationPath:i,isFolder:n};let c=Gr(o,a),l=Array(e.length),u=new Set;if(!n){let t=`${c}/`,r=!1;for(let n=0;n<e.length;n++){let a=e[n];if(a!==i&&a.startsWith(t))return{error:`"${c}" already exists.`};let o=a===i?c:a;if(u.has(o))return{error:`"${c}" already exists.`};u.add(o),l[n]=o,a===i&&(r=!0)}return r?{nextFiles:l,sourcePath:i,destinationPath:c,isFolder:n}:{error:`Could not find the selected file to rename.`}}let d=`${i}/`,f=`${c}/`,p=0;for(let t=0;t<e.length;t++){let n=e[t],r=n===i||n.startsWith(d);if(!r&&(n===c||n.startsWith(f)))return{error:`"${c}" already exists.`};let a=r?`${c}${n.slice(i.length)}`:n;if(u.has(a))return{error:`"${c}" already exists.`};u.add(a),l[t]=a,r&&p++}return p===0?{error:`Could not find the selected folder to rename.`}:{nextFiles:l,sourcePath:i,destinationPath:c,isFolder:n}}function qr(e){return e.endsWith(`/`)}function Jr(e){let t=e.endsWith(`/`)?e.slice(0,-1):e,n=t.lastIndexOf(`/`),r=n<0?t:t.slice(n+1);return e.endsWith(`/`)?`${r}/`:r}function Yr(e){let t=[],n=new Set;for(let r of e)n.has(r)||(n.add(r),t.push(r));let r=new Set;for(let e of t.toSorted((e,t)=>e.length===t.length?e.localeCompare(t):e.length-t.length)){let t=(e.endsWith(`/`)?e.slice(0,-1):e).split(`/`),n=!1;for(let e=0;e<t.length-1;e+=1){let i=`${t.slice(0,e+1).join(`/`)}/`;if(r.has(i)){n=!0;break}}n||r.add(e)}return t.filter(e=>r.has(e))}function Xr(e,t){return t.includes(e)?Yr(t):[e]}function Zr(e,t){return e===t?!0:e==null||t==null?!1:e.kind===t.kind&&e.directoryPath===t.directoryPath&&e.flattenedSegmentPath===t.flattenedSegmentPath&&e.hoveredPath===t.hoveredPath}function Qr(e,t){return{draggedPaths:e,target:t}}function $r(e,t){if(t.kind!==`directory`||t.directoryPath==null)return!1;for(let n of e)if(qr(n)&&(t.directoryPath===n||t.directoryPath.startsWith(n)))return!0;return!1}function ei(e,t){return t.kind===`root`||t.directoryPath==null?Jr(e):t.directoryPath}function ti(e,t){let n=e.map(e=>{let n=ei(e,t);return n===e?null:{from:e,to:n,type:`move`}}).filter(e=>e!=null);return n.length===0?null:{operations:n,result:{draggedPaths:e,operation:n.length===1?`move`:`batch`,target:t}}}function ni(e,t){if(e===t)return!0;if(e.length!==t.length)return!1;for(let n=0;n<e.length;n+=1)if(e[n]!==t[n])return!1;return!0}function ri(e,t,n){let{paths:r,preparedInput:i}=e;if(i==null){if(r==null)throw Error(`FileTree requires paths or preparedInput`);return{paths:r,preparedInput:void 0}}let a=i.paths;if(r==null)return{paths:a,preparedInput:i};if(!ni(Vr.preparePaths(r,n==null?{}:{sort:n}),a))throw Error(`FileTree ${t} received paths and preparedInput for different path lists`);return{paths:a,preparedInput:i}}function ii(e){return e.operation===`add`||e.operation===`remove`||e.operation===`move`||e.operation===`batch`}function ai(e,t,n){if(e===t)return n;let r=t.endsWith(`/`)?t:`${t}/`;return e.startsWith(r)?`${n.endsWith(`/`)?n:`${n}/`}${e.slice(r.length)}`:e}function oi(e,t){if(e===t)return!0;let n=t.endsWith(`/`)?t:`${t}/`;return e.startsWith(n)}function si(e,t,n=!1){if(e==null)return null;switch(t.operation){case`add`:case`expand`:case`collapse`:case`mark-directory-unloaded`:case`begin-child-load`:case`apply-child-patch`:case`complete-child-load`:case`fail-child-load`:case`cleanup`:return e;case`remove`:return oi(e,t.path)?n?e:null:e;case`move`:return ai(e,t.from,t.to);case`batch`:{let r=e;for(let e of t.events)if(r=si(r,e,n),r==null)return null;return r}}}function ci(e){return{canonicalChanged:e.canonicalChanged,projectionChanged:e.projectionChanged,visibleCountDelta:e.visibleCountDelta}}function li(e){switch(e.operation){case`add`:return{...ci(e),operation:`add`,path:e.path};case`remove`:return{...ci(e),operation:`remove`,path:e.path,recursive:e.recursive};case`move`:return{...ci(e),from:e.from,operation:`move`,to:e.to}}}function ui(e){return{...ci(e),events:e.events.filter(e=>e.operation===`add`||e.operation===`remove`||e.operation===`move`).map(e=>li(e)),operation:`batch`}}function di(e){switch(e.operation){case`add`:case`remove`:case`move`:return li(e);case`batch`:return ui(e);default:return null}}function fi(e,t){if(e.size!==t.length)return!1;for(let n of t)if(!e.has(n))return!1;return!0}function pi(e){let t=e.endsWith(`/`)?e.slice(0,-1):e;if(t.length===0)return[];let n=t.split(`/`);return n.slice(0,-1).map((e,t)=>`${n.slice(0,t+1).join(`/`)}/`)}function mi(e){return pi(e).at(-1)??null}function hi(e,t){return t==null?e:e.startsWith(t)?e.slice(t.length):e}function gi(e){return e.endsWith(`/`)}var _i=e=>e.toLowerCase();function vi(e){let t=e.endsWith(`/`)?e.slice(0,-1):e,n=t.lastIndexOf(`/`);return n<0?t:t.slice(n+1)}function yi(e){return e.endsWith(`/`)?e.slice(0,-1):e}function bi(e,t){return t&&!e.endsWith(`/`)?`${e}/`:e}var xi=e=>{let t=e.trim();return t.length===0?``:(t.includes(`\\`)?t.replaceAll(`\\`,`/`):t).toLowerCase()},Si=Symbol(`FILE_TREE_RENAME_VIEW`),Ci=512,wi=512;function Ti(e){return e===`top`||e===`center`?e:`nearest`}function Ei(e,t,n){if(e===0)return-1;if(n!=null){let e=t(n);if(e!=null)return e;let r=pi(n);for(let e=r.length-1;e>=0;--e){let n=r[e];if(n==null)continue;let i=t(n);if(i!=null)return i}}return 0}function Di(e,t,n){if(e.paths.length===0)return{focusedIndex:-1,getParentIndex:e.getParentIndex,paths:e.paths,posInSetByIndex:e.posInSetByIndex,setSizeByIndex:e.setSizeByIndex};if(t==null)return{focusedIndex:0,getParentIndex:e.getParentIndex,paths:e.paths,posInSetByIndex:e.posInSetByIndex,setSizeByIndex:e.setSizeByIndex};let r=n??(t=>e.visibleIndexByPath.get(t)??null);return{focusedIndex:Ei(e.paths.length,r,t),getParentIndex:e.getParentIndex,paths:e.paths,posInSetByIndex:e.posInSetByIndex,setSizeByIndex:e.setSizeByIndex}}var Oi=class e{static{Object.defineProperty(e.prototype,Si,{configurable:!0,value(){return{cancel:()=>{this.#J()},commit:()=>{this.#Y()},getPath:()=>this.#T,getValue:()=>this.#E,isActive:()=>this.#T!=null,setValue:e=>{this.#X(e)}}},writable:!0})}#e;#t=new Set;#n=new Map;#r=null;#i=null;#a=new Map;#o=new Map;#s=-1;#c=null;#l=!1;#u=e=>-1;#d=new Map;#f=null;#p=null;#m=null;#h=null;#g=null;#_;#v;#y;#b=[];#x=new Int32Array;#S=new Int32Array;#C=void 0;#w=!1;#T=null;#E=``;#D=!1;#O=new Set;#k=new Set;#A=[];#j;#M=null;#N=null;#P=null;#F=null;#I=null;#L=null;#R=null;#z=0;#B=null;#V=new Set;#H=0;#U;#W=0;#G=!1;#K=0;#q;constructor(e){let{dragAndDrop:t,fileTreeSearchMode:n,initialSearchQuery:r,initialSelectedPaths:i,renaming:a,onSearchChange:o,paths:s,preparedInput:c,...l}=e,u=ri({paths:s,preparedInput:c},`constructor`,l.sort);this.#e=l,t!=null&&t!==!1&&(this.#r=t===!0?{}:t),this.#w=a!=null&&a!==!1,a!=null&&a!==!1&&a!==!0&&(this.#C=a.canRename,this.#v=a.onError,this.#_=a.onRename),this.#y=o,this.#j=n??`hide-non-matches`,this.#U=this.#ue(u.paths,u.preparedInput);let d=i?.map(e=>this.#Pe(e)).filter(e=>e!=null)??[],f=d.at(-1)??null;d.length>0&&(this.#V=new Set(d),this.#B=f,this.#H=1),this.#Me(f,!1),r!=null&&this.#Ee(r,!1),this.#q=this.#Ve()}destroy(){this.#q?.(),this.#q=null,this.#n.clear(),this.#t.clear(),this.#d.clear(),this.#i=null,this.#ge()}focusFirstItem(){this.#xe().length>0&&this.#Ie(0)}focusLastItem(){this.#K<=0||(this.#Le(),this.#Ie(this.#K-1))}focusNextItem(){this.#je(1)}focusParentItem(){if(this.#c==null)return;let e=mi(this.#c);if(e==null)return;let t=this.#Q(e);t>=0&&this.#Ie(t)}focusPath(e){let t=this.#U.getPathInfo(e)?.path??null;if(t==null)return;this.#Le();let n=this.#Q(t);n>=0&&this.#Ie(n)}scrollToPath(e,t){let n=this.#U.getPathInfo(e)?.path??null;if(n==null)return;this.#Le();let r=this.#Se(n);r<0||this.#Ne(r)!=null&&(t?.focus!==!1&&this.#Ie(r,!1),this.#R={id:this.#z+=1,offset:Ti(t?.offset),visibleIndex:r},this.#Oe())}focusMountedPathFromInput(e){let t=this.#U.getPathInfo(e)?.path??null;if(t==null)return;let n=this.#Q(t);n>=0&&this.#Ie(n)}focusNearestPath(e){let t=this.resolveNearestVisiblePath(e);if(t==null)return null;let n=this.#Q(t);return n>=0?(this.#Ie(n),this.#xe()[n]??t):null}focusPreviousItem(){this.#je(-1)}getFocusedIndex(){return this.#s}getFocusedItem(){return this.#c==null?null:this.#$(this.#c)}getFocusedPath(){return this.#c}getScrollRequest(){return this.#R}clearScrollRequest(e){this.#R?.id===e&&(this.#R=null)}resolveNearestVisiblePath(e){let t=this.#xe();if(this.#K===0)return null;if(e==null)return this.#c??t[0]??null;let n=this.#U.getPathInfo(e)?.path??e,r=this.#Q(n);return r>=0?t[r]??n:this.#Z(n)??this.#c??t[0]??null}getSelectedPaths(){return[...this.#V]}getSelectionVersion(){return this.#H}getVisibleCount(){return this.#K}getVisibleRows(e,t){if(t<e||this.#K===0)return[];let n=Math.max(0,e),r=Math.min(this.#K-1,t);if(r<n)return[];let i=r-n+1;if(this.#I==null&&!this.#l&&r>=this.#b.length&&i<=wi){let e=[];for(let t=n;t<=r;t+=1){let n=this.#U.getVisibleRowContext(t);if(n==null)break;e.push(this.#te(n))}return e}if(!this.#l&&r>=this.#b.length&&this.#Le(),this.#I!=null){let e=Array.from({length:r-n+1},(e,t)=>this.#Ce(n+t)),t=new Map,i=e[0]??-1,a=i;for(let n=1;n<=e.length;n+=1){let r=e[n];r!=null&&r===a+1?a=r:(i>=0&&this.#U.getVisibleSlice(i,a).forEach((e,n)=>{t.set(i+n,e)}),r==null?(i=-1,a=-1):(i=r,a=r))}return Array.from({length:r-n+1},(e,r)=>{let i=n+r,a=this.#Ce(i),o=t.get(a),s=this.#b[a];if(o==null||s==null)throw Error(`Missing projection row for filtered visible index ${String(i)}`);return this.#ee(o,i,a,{ancestorPaths:this.#ie(a),path:s})})}return this.#U.getVisibleSlice(n,r).map((e,t)=>{let r=n+t,i=this.#b[r];if(i==null)throw Error(`Missing projection path for visible index ${String(r)}`);return this.#ee(e,r,r,{ancestorPaths:this.#ie(r),path:i})})}getStickyRowCandidates(e,t){if(this.#I!=null)return null;if(this.#K===0||e<=0||t<=0)return[];let n=[];for(let r=0;r<this.#K;r+=1){let i=e+r*t,a=Math.min(this.#K-1,Math.floor(i/t)),o=this.#ne(a,r)??(a>0?this.#ne(a-1,r):void 0);if(o==null)break;n.push({row:this.#te(o),subtreeEndIndex:o.subtreeEndIndex})}return n}getItem(e){let t=this.#U.getPathInfo(e);return t==null?null:this.#$(t.path,t)}resolveMountedDirectoryPathFromInput(e){let t=this.#U.getPathInfo(e);return t?.kind===`directory`?t.path:null}toggleMountedDirectoryFromInput(e){let t=this.resolveMountedDirectoryPathFromInput(e);t!=null&&(this.#N!=null&&this.#N.length>0&&(this.#O.has(t)?this.#O.delete(t):this.#U.isExpanded(t)&&this.#O.add(t)),this.#He(t))}selectAllVisiblePaths(){this.#Le();let e=[...this.#xe()];this.#oe(e,this.#c??this.#B)}selectOnlyPath(e){let t=this.#Pe(e);t!=null&&this.#oe([t],t)}selectOnlyMountedPathFromInput(e){this.#oe([e],e)}selectPath(e){let t=this.#Pe(e);t==null||this.#V.has(t)||this.#oe([...this.#V,t])}deselectPath(e){let t=this.#Pe(e);t!=null&&this.#V.has(t)&&this.#oe([...this.#V].filter(e=>e!==t))}toggleFocusedSelection(){this.#c!=null&&this.togglePathSelectionFromInput(this.#c)}togglePathSelection(e){let t=this.#Pe(e);t!=null&&(this.#V.has(t)?this.deselectPath(t):this.selectPath(t))}togglePathSelectionFromInput(e){let t=this.#Pe(e);t!=null&&(this.#V.has(t)?this.#oe([...this.#V].filter(e=>e!==t),t):this.#oe([...this.#V,t],t))}selectPathRange(e,t){let n=this.#Pe(e);if(n==null)return;this.#Le();let r=this.#B,i=r==null?-1:this.#we(r),a=this.#we(n);if(i===-1||a===-1){let e=t?[...this.#V,n]:[n];this.#oe(e,n);return}let[o,s]=i<=a?[i,a]:[a,i],c=this.#xe().slice(o,s+1),l=t?[...this.#V,...c]:c;this.#oe(l,r)}extendSelectionFromFocused(e){if(this.#c==null)return;let t=this.#s;if(t===-1)return;let n=Math.min(this.#K-1,Math.max(0,t+e));if(n===t)return;!this.#l&&n>=this.#b.length&&this.#Le();let r=this.#xe(),i=r[t]??null,a=r[n]??null;if(i==null||a==null)return;let o=new Set(this.#V);o.has(i)&&o.has(a)?o.delete(i):o.add(a),this.#oe([...o],this.#B??i,!1),this.#Ie(n)}getDragAndDropConfig(){return this.#r}isDragAndDropEnabled(){return this.#r!=null}getDragSession(){return this.#i==null?null:{draggedPaths:[...this.#i.draggedPaths],primaryPath:this.#i.primaryPath,target:this.#i.target==null?null:{...this.#i.target}}}startDrag(e){if(this.#r==null)return!1;let t=this.#Pe(e);if(t==null||this.#N!=null&&this.#N.length>0)return!1;let n=this.getSelectedPaths(),r=Xr(t,n);return this.#r.canDrag?.(r)!==!1&&(n.includes(t)||this.#oe([t],t,!1),this.#Fe(t),this.#i={draggedPaths:r,primaryPath:t,target:null},this.#Oe(),!0)}setDragTarget(e){let t=this.#i;if(t==null)return;let n=e;if(n!=null){let e=Qr(t.draggedPaths,n);($r(t.draggedPaths,n)||this.#r?.canDrop?.(e)===!1)&&(n=null)}Zr(t.target,n)||(this.#i={...t,target:n},this.#Oe())}cancelDrag(){this.#i!=null&&(this.#i=null,this.#Oe())}completeDrag(){let e=this.#i;if(e==null)return!1;this.#i=null;let t=e.target==null?null:{...e.target};if(t==null)return this.#Oe(),!1;let n=Qr(e.draggedPaths,t);if($r(e.draggedPaths,t)||this.#r?.canDrop?.(n)===!1)return this.#Oe(),!1;let r=ti(e.draggedPaths,t);if(r==null)return this.#Oe(),!1;try{if(r.operations.length===1){let e=r.operations[0];if(e==null||e.type!==`move`)throw Error(`Expected a single move operation for one-item drops`);this.#U.move(e.from,e.to,{collision:e.collision})}else this.#le(r.operations),this.#U.batch(r.operations)}catch(e){return this.#Oe(),this.#r?.onDropError?.(e instanceof Error?e.message:String(e),n),!1}return this.#r?.onDropComplete?.(r.result),!0}subscribe(e){return this.#t.add(e),e(),()=>{this.#t.delete(e)}}add(e){this.#U.add(e)}remove(e,t={}){this.#U.remove(e,t)}move(e,t,n={}){this.#U.move(e,t,n)}batch(e){this.#U.batch(e)}onMutation(e,t){let n=e,r=t,i=this.#n.get(n);return i??(i=new Set,this.#n.set(n,i)),i.add(r),()=>{let e=this.#n.get(n);e?.delete(r),e?.size===0&&this.#n.delete(n)}}setSearch(e){this.#Ee(e,!0)}openSearch(e=``){this.#Ee(e,!0)}closeSearch(){this.#Ee(null,!0)}isSearchOpen(){return this.#N!==null}getSearchValue(){return this.#N??``}getSearchMatchingPaths(){return this.#A}focusNextSearchMatch(){this.#Te(1)}focusPreviousSearchMatch(){this.#Te(-1)}startRenaming(e=this.#c??``,t={}){if(!this.#w)return!1;let n=this.#U.getPathInfo(e);if(n==null)return!1;let r=n.path,i=gi(r),a=yi(r);if(this.#C?.({isFolder:i,path:a})===!1)return!1;for(let e of pi(r))this.#U.isExpanded(e)||this.#U.expand(e);return this.#oe([r],r,!1),this.#N!=null&&(this.#Ee(null,!1),this.#y?.(this.#N)),this.#Fe(r),this.#T=r,this.#E=vi(r),this.#D=t.removeIfCanceled??!1,this.#Oe(),!0}#J(){if(this.#T==null)return;let e=this.#T,t=this.#D;this.#T=null,this.#E=``,this.#D=!1,t?this.remove(e,gi(e)?{recursive:!0}:void 0):(this.#Fe(e),this.#Oe())}#Y(){let e=this.#T;if(e==null)return;if(this.#D&&this.#E.trim().length===0){this.#T=null,this.#E=``,this.#D=!1,this.remove(e,gi(e)?{recursive:!0}:void 0);return}let t=gi(e),n=Kr({files:this.#U.list(),isFolder:t,nextBasename:this.#E,path:yi(e)});this.#T=null,this.#E=``,this.#D=!1,`error`in n?(this.#Fe(e),this.#v?.(n.error),this.#Oe()):n.sourcePath===n.destinationPath?(this.#Fe(e),this.#Oe()):(this.#_?.({destinationPath:n.destinationPath,isFolder:n.isFolder,sourcePath:n.sourcePath}),this.move(bi(n.sourcePath,t),bi(n.destinationPath,t)))}#X(e){this.#T!=null&&this.#E!==e&&(this.#E=e,this.#Oe())}resetPaths(e,t={}){let n=!Array.isArray(e),r=n?void 0:e,i=n?e:t,a=this.#U.list().length,o=this.#K,s=ri({paths:r,preparedInput:i.preparedInput},`resetPaths`,this.#e.sort),c=this.#ue(s.paths,s.preparedInput,i.initialExpandedPaths),l=this.#c,u=this.#T,d=this.getSelectedPaths(),f=this.#B;this.#q?.(),this.#U=c,this.#d.clear(),this.#ge();let p=d.map(e=>c.getPathInfo(e)?.path??null).filter(e=>e!=null),m=!fi(this.#V,p);this.#V=new Set(p),m&&(this.#H+=1),this.#B=f==null?null:c.getPathInfo(f)?.path??null,this.#T=u==null?null:c.getPathInfo(u)?.path??null,this.#T??(this.#E=``,this.#D=!1),this.#Me(l,l!=null||p.length>0||this.#B!=null),this.#q=this.#Ve(),this.#Oe(),this.#ke({canonicalChanged:!0,operation:`reset`,pathCountAfter:s.paths.length,pathCountBefore:a,projectionChanged:!0,usedPreparedInput:i.preparedInput!=null,visibleCountDelta:this.#K-o})}#Z(e){this.#Le();let t=mi(e),n=hi(e,t),r=null,i=null;for(let e of this.#xe()){if(mi(e)!==t)continue;let a=hi(e,t);if(a<n)r=e;else if(a>n){i=e;break}}return r??i}#Q(e){let t=this.#we(e);if(t!==-1)return t;let n=pi(e);for(let e=n.length-1;e>=0;--e){let t=n[e];if(t==null)continue;let r=this.#we(t);if(r!==-1)return r}return this.#xe().length>0?0:-1}#$(e,t){let n=this.#d.get(e);if(n!=null)return n;let r=t??this.#U.getPathInfo(e);if(r==null)return null;let i=r.kind===`directory`?this.#se(r.path):this.#ce(r.path);return this.#d.set(r.path,i),i}#ee(e,t,n,r){return{ancestorPaths:r.ancestorPaths,depth:e.depth,flattenedSegments:e.flattenedSegments?.map(e=>({isTerminal:e.isTerminal,name:e.name,path:e.path})),hasChildren:e.hasChildren,index:t,isExpanded:e.isExpanded,isFlattened:e.isFlattened,isFocused:r.path===this.#c,isSelected:this.#V.has(r.path),kind:e.kind,level:e.depth,name:e.name,path:r.path,posInSet:r.posInSet??this.#x[n]??0,setSize:r.setSize??this.#S[n]??0}}#te(e){return this.#ee(e.row,e.index,e.index,{ancestorPaths:e.ancestorPaths,path:e.row.path,posInSet:e.posInSet,setSize:e.setSize})}#ne(e,t){let n=this.#U.getVisibleRowContext(e);return n==null?void 0:n.ancestorRows[t]??(t===n.ancestorRows.length&&n.row.kind===`directory`&&n.row.isExpanded?n:void 0)}#re(e){let t=this.#a.get(e);if(t!=null)return t;let n=this.#u(e),r=n<0?[]:[...this.#re(n),n];return this.#a.set(e,r),r}#ie(e){let t=this.#o.get(e);if(t!=null)return t;let n=this.#re(e).map(e=>this.#b[e]??``).filter(e=>e!==``);return this.#o.set(e,n),n}#ae(e){this.#U.collapse(e)}#oe(e,t=this.#B,n=!0){let r=[...new Set(e)],i=!fi(this.#V,r),a=this.#B!==t;(i||a)&&(this.#V=new Set(r),this.#B=t,i&&(this.#H+=1),n&&this.#Oe())}#se(e){return{collapse:()=>{this.#ae(e)},deselect:()=>{this.deselectPath(e)},expand:()=>{this.#Ae(e)},focus:()=>{this.focusPath(e)},getPath:()=>e,isDirectory:()=>!0,isExpanded:()=>this.#U.isExpanded(e),isFocused:()=>this.#c===e,isSelected:()=>this.#V.has(e),select:()=>{this.selectPath(e)},toggleSelect:()=>{this.togglePathSelection(e)},toggle:()=>{this.#He(e)}}}#ce(e){return{deselect:()=>{this.deselectPath(e)},focus:()=>{this.focusPath(e)},getPath:()=>e,isDirectory:()=>!1,isFocused:()=>this.#c===e,isSelected:()=>this.#V.has(e),select:()=>{this.selectPath(e)},toggleSelect:()=>{this.togglePathSelection(e)}}}#le(e){let t=this.#U.list();this.#ue(t).batch(e)}#ue(e,t,n){return new Vr({...this.#e,paths:e,preparedInput:t,...n===void 0?{}:{initialExpandedPaths:n}})}#de(){return this.#h??=this.#U.list(),this.#h}#fe(){if(this.#m!=null)return this.#m;let e=new Set;for(let t of this.#de()){e.add(t);for(let n of pi(t))e.add(n)}return this.#m=[...e].sort(),this.#m}#pe(){return this.#g??=this.#de().map(_i),this.#g}#me(){return this.#f??=this.#fe().filter(e=>e.endsWith(`/`)),this.#f}#he(){return this.#p??=this.#me().map(_i),this.#p}#ge(){this.#f=null,this.#p=null,this.#m=null,this.#h=null,this.#g=null}#_e(){return this.#me().filter(e=>this.#U.isExpanded(e))}#ve(e){let t=new Set(this.#M??[]);if(e)for(let e of this.#V)for(let n of pi(e))t.add(n);this.#ye(t)}#ye(e){this.#G=!0;try{for(let t of this.#me()){let n=e.has(t),r=this.#U.isExpanded(t);n&&!r?this.#U.expand(t):!n&&r&&this.#U.collapse(t)}}finally{this.#G=!1}}#be(){if(this.#N==null||this.#N.length===0){this.#I=null,this.#L=null,this.#F=null,this.#K=this.#W;return}let e=this.#b;if(this.#j!==`hide-non-matches`||this.#k.size===0){this.#I=null,this.#L=null,this.#F=null,this.#K=this.#W;return}let t=[],n=[],r=new Map,i=this.#P;for(let[a,o]of e.entries())i?.has(o)===!0&&(r.set(o,n.length),t.push(a),n.push(o));this.#I=t,this.#L=n,this.#F=r,this.#K=n.length}#xe(){return this.#L??this.#b}#Se(e){return this.#L==null?this.#U.getVisibleIndex(e)??-1:this.#F?.get(e)??-1}#Ce(e){return this.#I?.[e]??e}#we(e){return this.#F?.get(e)??this.#U.getVisibleIndex(e)??-1}#Te(e){let t=this.#A;if(t.length===0)return;let n=this.#c,r=n==null?-1:t.indexOf(n),i=t[r<0?e>0?0:t.length-1:Math.min(t.length-1,Math.max(0,r+e))];i!=null&&this.focusPath(i)}#Ee(e,t){let n=e==null?null:xi(e),r=this.#N;if(r!==n){if(r==null&&n!=null&&(this.#M=this.#_e()),this.#N=n,n==null)this.#O.clear(),this.#ve(!0),this.#M=null,this.#k.clear(),this.#A=[],this.#P=null,this.#Me(this.#c,!0);else if(n.length===0)this.#O.clear(),this.#ve(!1),this.#k.clear(),this.#A=[],this.#P=null,this.#Me(this.#c,!0);else{let e=this.#De();this.#Me(e,!0)}t&&(this.#y?.(this.#N),this.#Oe())}}#De(){if(this.#N==null||this.#N.length===0)return this.#k.clear(),this.#A=[],this.#c;this.#Re();let e=this.#N,t=this.#de(),n=this.#pe(),r=[],i=new Set,a=null;for(let o=0;o<t.length;o+=1){if(!n[o].includes(e))continue;let s=t[o];r.push(s),i.add(s),a??=s}let o=this.#me(),s=this.#he();for(let t=0;t<o.length;t+=1){if(!s[t].includes(e))continue;let n=o[t];i.has(n)||(r.push(n),i.add(n),a??=n)}this.#k=i,this.#A=r;let c=this.#j===`hide-non-matches`&&r.length>0?new Set:null;this.#P=c;let l=this.#j===`expand-matches`?new Set(this.#M??[]):new Set;for(let e of r){c?.add(e),e.endsWith(`/`)&&l.add(e);for(let t of pi(e))l.add(t),c?.add(t)}for(let e of this.#O)if(l.delete(e),c!=null){c.add(e);for(let t of pi(e))c.add(t)}return this.#ye(l),a??this.#c}#Oe(){for(let e of this.#t)e()}#ke(e){this.#n.get(e.operation)?.forEach(t=>{t(e)}),this.#n.get(`*`)?.forEach(t=>{t(e)})}#Ae(e){for(let t of pi(e))this.#U.isExpanded(t)||this.#U.expand(t);this.#U.isExpanded(e)||this.#U.expand(e)}#je(e){let t=this.#K;if(t===0)return;let n=this.#s===-1?0:this.#s,r=Math.min(t-1,Math.max(0,n+e));(r!==n||this.#s===-1)&&(!this.#l&&this.#I==null&&r>=this.#b.length&&this.#Le(),this.#Ie(r))}#Me(e,t=!0){let n=this.#U.getVisibleCount();this.#W=n;let r=Di(this.#U.getVisibleTreeProjectionData(t?void 0:Math.min(n,Ci)),e,t?e=>this.#U.getVisibleIndex(e):void 0);this.#a.clear(),this.#o.clear(),this.#l=r.paths.length>=n,this.#u=r.getParentIndex,this.#b=r.paths,this.#x=r.posInSetByIndex,this.#S=r.setSizeByIndex,this.#be(),this.#s=e==null?this.#xe().length>0?0:-1:this.#Q(e),this.#c=this.#s<0?null:this.#Ne(this.#s)}#Ne(e){return this.#xe()[e]??(this.#I==null?this.#U.getVisibleRowContext(e)?.row.path??null:null)}#Pe(e){return this.#U.getPathInfo(e)?.path??null}#Fe(e){if(e==null)return;let t=this.#Q(e);t>=0&&this.#Ie(t,!1)}#Ie(e,t=!0){let n=this.#Ne(e);n!=null&&(this.#s!==e||this.#c!==n)&&(this.#s=e,this.#c=n,t&&this.#Oe())}#Le(){this.#l||this.#Me(this.#c,!0)}#Re(){if(this.#O.size!==0)for(let e of[...this.#O])this.resolveMountedDirectoryPathFromInput(e)!==e&&this.#O.delete(e)}#ze(e){if(this.#O.size===0)return;let t=new Set;for(let n of this.#O){let r=si(n,e);if(r==null)continue;let i=this.#U.getPathInfo(r)?.path??null;i!=null&&i.endsWith(`/`)&&t.add(i)}this.#O=t}#Be(e){this.#ze(e);let t=si(this.#T,e);t==null&&this.#T!=null&&(this.#E=``),this.#T=t;let n=si(this.#c,e,!0),r=[...this.#V].map(t=>si(t,e)).filter(e=>e!=null).map(e=>this.#U.getPathInfo(e)?.path??null).filter(e=>e!=null),i=si(this.#B,e),a=i==null?null:this.#U.getPathInfo(i)?.path??null,o=[...new Set(r)];return fi(this.#V,o)||(this.#V=new Set(o),this.#H+=1),this.#B=a,n}#Ve(){return this.#U.on(`*`,e=>{if(this.#G)return;e.canonicalChanged&&(this.#d.clear(),this.#ge()),this.#i!=null&&ii(e)&&(this.#i=null);let t=ii(e)?this.#Be(e):this.#c,n;if(this.#N!=null&&this.#N.length>0){let e=this.#De();n=this.#c!=null&&this.#P?.has(this.#c)===!0?this.#c:e}else n=this.#N===``?this.#c:t;let r=this.#N!=null||e.operation!==`expand`&&e.operation!==`collapse`;this.#Me(n,r),this.#Oe();let i=di(e);i!=null&&this.#ke(i)})}#He(e){this.#U.isExpanded(e)?this.#ae(e):this.#Ae(e)}},ki=e=>{if(e==null||e.length===0)return`0`;let t=`${e.length}`;for(let n of e)t+=`\0${n.path}\0${n.status}`;return t};function Ai(e){let t=e.endsWith(`/`),n=``,r=-1;for(let t=0;t<=e.length;t+=1)e[t]!==`/`&&t!==e.length?r===-1&&(r=t):r!==-1&&(n!==``&&(n+=`/`),n+=e.slice(r,t),r=-1);return n===``?null:{isDirectory:t,path:n}}function ji(e){let t=e.endsWith(`/`)?e.slice(0,-1):e;if(t.length===0)return[];let n=[],r=0;for(;;){let e=t.indexOf(`/`,r);if(e===-1)break;n.push(t.slice(0,e+1)),r=e+1}return n}function Mi(e,t){return t?`${e}/`:e}function Ni(e,t=null){let n=ki(e==null?void 0:[...e]);if(n===`0`)return null;if(t?.signature===n)return t;let r=new Map,i=new Set,a=new Set,o=new Map;for(let t of e??[]){let e=Fi(t);e!=null&&Ri({canonicalPath:e.canonicalPath,changeCountByDirectoryPath:o,directoriesWithChanges:i,ignoredDirectoryPaths:a,isDirectory:e.isDirectory,status:t.status,statusByPath:r})}return r.size===0?null:{changeCountByDirectoryPath:o,directoriesWithChanges:i,ignoredDirectoryPaths:a,signature:n,statusByPath:r}}function Pi(e,t){let n=t?.remove??[],r=t?.set??[];if(n.length===0&&r.length===0)return e;let i=new Map(e?.statusByPath),a=new Set(e?.directoriesWithChanges),o=new Set(e?.ignoredDirectoryPaths),s=new Map(e?.changeCountByDirectoryPath),c=!1;for(let e of n){let t=Ii(e);t!=null&&(c=Li({canonicalPath:t.canonicalPath,changeCountByDirectoryPath:s,directoriesWithChanges:a,ignoredDirectoryPaths:o,statusByPath:i})||c)}for(let e of r){let t=Fi(e);t!=null&&(c=Ri({canonicalPath:t.canonicalPath,changeCountByDirectoryPath:s,directoriesWithChanges:a,ignoredDirectoryPaths:o,isDirectory:t.isDirectory,status:e.status,statusByPath:i})||c)}return c?i.size===0?null:{changeCountByDirectoryPath:s,directoriesWithChanges:a,ignoredDirectoryPaths:o,signature:Vi(i),statusByPath:i}:e}function Fi(e){return Ii(e.path)}function Ii(e){let t=Ai(e);if(t!=null)return{canonicalPath:Mi(t.path,t.isDirectory),isDirectory:t.isDirectory}}function Li({canonicalPath:e,changeCountByDirectoryPath:t,directoriesWithChanges:n,ignoredDirectoryPaths:r,statusByPath:i}){let a=i.get(e);return a!=null&&(i.delete(e),a===`ignored`&&e.endsWith(`/`)&&r.delete(e),Bi(t,n,e),!0)}function Ri({canonicalPath:e,changeCountByDirectoryPath:t,directoriesWithChanges:n,ignoredDirectoryPaths:r,isDirectory:i,status:a,statusByPath:o}){let s=o.get(e);return s!==a&&(s??zi(t,n,e),o.set(e,a),a===`ignored`&&i?r.add(e):i&&r.delete(e),!0)}function zi(e,t,n){for(let r of ji(n))e.set(r,(e.get(r)??0)+1),t.add(r)}function Bi(e,t,n){for(let r of ji(n)){let n=(e.get(r)??0)-1;n>0?e.set(r,n):(e.delete(r),t.delete(r))}}function Vi(e){let t=`${e.size}`;for(let[n,r]of e)t+=`\0${n}\0${r}`;return t}var J,Hi,Ui,Wi,Gi,Ki,qi,Ji,Yi,Xi,Zi={},Qi=[],$i=Array.isArray,ea=Qi.slice,ta=Object.assign;function na(e){e&&e.parentNode&&e.remove()}function ra(e,t,n){var r,i,a,o={};for(a in t)a==`key`?r=t[a]:a==`ref`&&typeof e!=`function`?i=t[a]:o[a]=t[a];return arguments.length>2&&(o.children=arguments.length>3?ea.call(arguments,2):n),ia(e,o,r,i,null)}function ia(e,t,n,r,i){var a={type:e,props:t,key:n,ref:r,__k:null,__:null,__b:0,__e:null,__c:null,constructor:void 0,__v:i??++Hi,__i:-1,__u:0};return i==null&&J.vnode!=null&&J.vnode(a),a}function aa(e){return e.children}function oa(e,t){this.props=e,this.context=t,this.__g=0}function sa(e,t){if(t==null)return e.__?sa(e.__,e.__i+1):null;for(var n;t<e.__k.length;t++)if((n=e.__k[t])!=null&&n.__e!=null)return n.__e;return typeof e.type==`function`?sa(e):null}function ca(e){var t,n;if((e=e.__)!=null&&e.__c!=null){for(e.__e=null,t=0;t<e.__k.length;t++)if((n=e.__k[t])!=null&&n.__e!=null){e.__e=n.__e;break}return ca(e)}}function la(e){(8&e.__g||!(e.__g|=8)||!Ui.push(e)||Gi++)&&Wi==J.debounceRendering||((Wi=J.debounceRendering)||queueMicrotask)(ua)}function ua(){for(var e,t,n,r,i,a,o,s,c=1;Ui.length;)Ui.length>c&&Ui.sort(Ki),e=Ui.shift(),c=Ui.length,8&e.__g&&(n=void 0,i=(r=(t=e).__v).__e,a=[],o=[],(s=t.__P)&&((n=ta({},r)).__v=r.__v+1,J.vnode&&J.vnode(n),va(s,n,r,t.__n,s.namespaceURI,32&r.__u?[i]:null,a,i??sa(r),!!(32&r.__u),o,s.ownerDocument),n.__v=r.__v,n.__.__k[n.__i]=n,ba(a,n,o),n.__e!=i&&ca(n)));Gi=0}function da(e,t,n,r,i,a,o,s,c,l,u,d){var f,p,m,h,g,_,v,y=r&&r.__k||Qi,b=t.length;for(c=fa(n,t,y,c,b),f=0;f<b;f++)(m=n.__k[f])!=null&&(p=m.__i==-1?Zi:y[m.__i]||Zi,m.__i=f,_=va(e,m,p,i,a,o,s,c,l,u,d),h=m.__e,m.ref&&p.ref!=m.ref&&(p.ref&&Ca(p.ref,null,m),u.push(m.ref,m.__c||h,m)),g==null&&h!=null&&(g=h),(v=!!(4&m.__u))||p.__k===m.__k?c=pa(m,c,e,v):typeof m.type==`function`&&_!==void 0?c=_:h&&(c=h.nextSibling),m.__u&=-7);return n.__e=g,c}function fa(e,t,n,r,i){var a,o,s,c,l,u=n.length,d=u,f=0;for(e.__k=Array(i),a=0;a<i;a++)(o=t[a])!=null&&typeof o!=`boolean`&&typeof o!=`function`?(c=a+f,(o=e.__k[a]=typeof o==`string`||typeof o==`number`||typeof o==`bigint`||o.constructor==String?ia(null,o,null,null,null):$i(o)?ia(aa,{children:o},null,null,null):o.constructor==null&&o.__b>0?ia(o.type,o.props,o.key,o.ref?o.ref:null,o.__v):o).__=e,o.__b=e.__b+1,s=null,(l=o.__i=ma(o,n,c,d))!=-1&&(d--,(s=n[l])&&(s.__u|=2)),s==null||s.__v==null?(l==-1&&(i>u?f--:i<u&&f++),typeof o.type!=`function`&&(o.__u|=4)):l!=c&&(l==c-1?f--:l==c+1?f++:(l>c?f--:f++,o.__u|=4))):e.__k[a]=null;if(d)for(a=0;a<u;a++)(s=n[a])!=null&&!(2&s.__u)&&(s.__e==r&&(r=sa(s)),wa(s,s));return r}function pa(e,t,n,r){var i,a;if(typeof e.type==`function`){for(i=e.__k,a=0;i&&a<i.length;a++)i[a]&&(i[a].__=e,t=pa(i[a],t,n,r));return t}e.__e!=t&&(r&&(t&&e.type&&!t.parentNode&&(t=sa(e)),n.insertBefore(e.__e,t||null)),t=e.__e);do t&&=t.nextSibling;while(t!=null&&t.nodeType==8);return t}function ma(e,t,n,r){var i,a,o,s=e.key,c=e.type,l=t[n],u=l!=null&&!(2&l.__u);if(l===null&&e.key==null||u&&s==l.key&&c==l.type)return n;if(r>+!!u){for(i=n-1,a=n+1;i>=0||a<t.length;)if((l=t[o=i>=0?i--:a++])!=null&&!(2&l.__u)&&s==l.key&&c==l.type)return o}return-1}function ha(e,t,n){t[0]==`-`?e.setProperty(t,n??``):e[t]=n??``}function ga(e,t,n,r,i){var a;e:if(t==`style`){if(typeof n==`string`)e.style.cssText=n;else{if(typeof r==`string`&&(e.style.cssText=r=``),r)for(t in r)n&&t in n||ha(e.style,t,``);if(n)for(t in n)r&&n[t]==r[t]||ha(e.style,t,n[t])}}else if(t[0]==`o`&&t[1]==`n`)a=t!=(t=t.replace(qi,`$1`)),(t=t.slice(2))[0].toLowerCase()!=t[0]&&(t=t.toLowerCase()),e.__l||={},e.__l[t+a]=n,n?r?n.l=r.l:(n.l=Ji,e.addEventListener(t,a?Xi:Yi,a)):e.removeEventListener(t,a?Xi:Yi,a);else{if(i==`http://www.w3.org/2000/svg`)t=t.replace(/xlink(H|:h)/,`h`).replace(/sName$/,`s`);else if(t!=`width`&&t!=`height`&&t!=`href`&&t!=`list`&&t!=`form`&&t!=`tabIndex`&&t!=`download`&&t!=`rowSpan`&&t!=`colSpan`&&t!=`role`&&t!=`popover`&&t in e)try{e[t]=n??``;break e}catch{}typeof n==`function`||(n==null||!1===n&&t[4]!=`-`?e.removeAttribute(t):e.setAttribute(t,t==`popover`&&n==1?``:n))}}function _a(e){return function(t){if(this.__l){var n=this.__l[t.type+e];if(t.u==null)t.u=Ji++;else if(t.u<n.l)return;return n(J.event?J.event(t):t)}}}function va(e,t,n,r,i,a,o,s,c,l,u){var d,f,p,m,h,g,_,v,y,b,x,S,C,w,ee,T,E,D,O,k,te,A=t.type;if(t.constructor!=null)return null;128&n.__u&&(c=!!(32&n.__u),n.__c.__z&&(s=t.__e=n.__e=(a=n.__c.__z)[0],n.__c.__z=null)),(d=J.__b)&&d(t);e:if(typeof A==`function`)try{if(v=t.props,y=`prototype`in A&&A.prototype.render,b=(d=A.contextType)&&r[d.__c],x=d?b?b.props.value:d.__:r,n.__c?2&(f=t.__c=n.__c).__g&&(f.__g|=1,_=!0):(y?t.__c=f=new A(v,x):(t.__c=f=new oa(v,x),f.constructor=A,f.render=Ta),b&&b.sub(f),f.props=v,f.state||(f.state={}),f.context=x,f.__n=r,p=!0,f.__g|=8,f.__h=[],f._sb=[]),y&&f.__s==null&&(f.__s=f.state),y&&A.getDerivedStateFromProps!=null&&(f.__s==f.state&&(f.__s=ta({},f.__s)),ta(f.__s,A.getDerivedStateFromProps(v,f.__s))),m=f.props,h=f.state,f.__v=t,p)y&&A.getDerivedStateFromProps==null&&f.componentWillMount!=null&&f.componentWillMount(),y&&f.componentDidMount!=null&&f.__h.push(f.componentDidMount);else{if(y&&A.getDerivedStateFromProps==null&&v!==m&&f.componentWillReceiveProps!=null&&f.componentWillReceiveProps(v,x),!(4&f.__g)&&f.shouldComponentUpdate!=null&&!1===f.shouldComponentUpdate(v,f.__s,x)||t.__v==n.__v){for(t.__v!=n.__v&&(f.props=v,f.state=f.__s,f.__g&=-9),t.__e=n.__e,t.__k=n.__k,t.__k.some(function(e){e&&(e.__=t)}),S=0;S<f._sb.length;S++)f.__h.push(f._sb[S]);f._sb=[],f.__h.length&&o.push(f);break e}f.componentWillUpdate!=null&&f.componentWillUpdate(v,f.__s,x),y&&f.componentDidUpdate!=null&&f.__h.push(function(){f.componentDidUpdate(m,h,g)})}if(f.context=x,f.props=v,f.__P=e,f.__g&=-5,C=J.__r,w=0,y){for(f.state=f.__s,f.__g&=-9,C&&C(t),d=f.render(f.props,f.state,f.context),ee=0;ee<f._sb.length;ee++)f.__h.push(f._sb[ee]);f._sb=[]}else do f.__g&=-9,C&&C(t),d=f.render(f.props,f.state,f.context),f.state=f.__s;while(8&f.__g&&++w<25);f.state=f.__s,f.getChildContext!=null&&(r=ta({},r,f.getChildContext())),y&&!p&&f.getSnapshotBeforeUpdate!=null&&(g=f.getSnapshotBeforeUpdate(m,h)),T=d,d!=null&&d.type===aa&&d.key==null&&(T=xa(d.props.children)),s=da(e,$i(T)?T:[T],t,n,r,i,a,o,s,c,l,u),t.__u&=-161,f.__h.length&&o.push(f),_&&(f.__g&=-4)}catch(e){if(t.__v=null,c||a!=null){if(e.then){for(E=0,D=!1,t.__u|=c?160:128,t.__c.__z=[],O=0;O<a.length;O++)(k=a[O])==null||D||(k.nodeType==8&&k.data==`$s`?(E>0&&t.__c.__z.push(k),E++,a[O]=null):k.nodeType==8&&k.data==`/$s`?(--E>0&&t.__c.__z.push(k),D=E===0,s=a[O],a[O]=null):E>0&&(t.__c.__z.push(k),a[O]=null));if(!D){for(;s&&s.nodeType==8&&s.nextSibling;)s=s.nextSibling;a[a.indexOf(s)]=null,t.__c.__z=[s]}t.__e=s}else{for(te=a.length;te--;)na(a[te]);ya(t)}}else t.__e=n.__e,t.__k=n.__k,e.then||ya(t);J.__e(e,t,n)}else s=t.__e=Sa(n.__e,t,n,r,i,a,o,c,l,u);return(d=J.diffed)&&d(t),128&t.__u?void 0:s}function ya(e){e&&e.__c&&(e.__c.__g|=4),e&&e.__k&&e.__k.forEach(ya)}function ba(e,t,n){for(var r=0;r<n.length;r++)Ca(n[r],n[++r],n[++r]);J.__c&&J.__c(t,e),e.some(function(t){try{e=t.__h,t.__h=[],e.some(function(e){e.call(t)})}catch(e){J.__e(e,t.__v)}})}function xa(e){return typeof e!=`object`||!e||e.__b&&e.__b>0?e:$i(e)?e.map(xa):ta({},e)}function Sa(e,t,n,r,i,a,o,s,c,l){var u,d,f,p,m,h,g,_,v=n.props,y=t.props,b=t.type;if(b==`svg`?i=`http://www.w3.org/2000/svg`:b==`math`?i=`http://www.w3.org/1998/Math/MathML`:i||=`http://www.w3.org/1999/xhtml`,a!=null){for(u=0;u<a.length;u++)if((m=a[u])&&`setAttribute`in m==!!b&&(b?m.localName==b:m.nodeType==3)){e=m,a[u]=null;break}}if(e==null){if(b==null)return l.createTextNode(y);e=l.createElementNS(i,b,y.is&&y),s&&=(J.__m&&J.__m(t,a),!1),a=null}if(b==null)v===y||s&&e.data==y||(e.data=y);else{if(a&&=ea.call(e.childNodes),v=n.props||Zi,!s&&a!=null)for(v={},u=0;u<e.attributes.length;u++)v[(m=e.attributes[u]).name]=m.value;for(u in v)if(m=v[u],u!=`children`){if(u==`dangerouslySetInnerHTML`)f=m;else if(!(u in y)){if(u==`value`&&`defaultValue`in y||u==`checked`&&`defaultChecked`in y)continue;ga(e,u,null,m,i)}}for(u in _=1&n.__u,y)m=y[u],u==`children`?p=m:u==`dangerouslySetInnerHTML`?d=m:u==`value`?h=m:u==`checked`?g=m:s&&typeof m!=`function`||v[u]===m&&!_||ga(e,u,m,v[u],i);if(d)s||f&&(d.__html==f.__html||d.__html==e.innerHTML)||(e.innerHTML=d.__html),t.__k=[];else if(f&&(e.innerHTML=``),da(b==`template`?e.content:e,$i(p)?p:[p],t,n,r,b==`foreignObject`?`http://www.w3.org/1999/xhtml`:i,a,o,a?a[0]:n.__k&&sa(n,0),s,c,l),a!=null)for(u=a.length;u--;)na(a[u]);s||(u=`value`,b==`progress`&&h==null?e.removeAttribute(`value`):h==null||h===e[u]&&(b!==`progress`||h)||ga(e,u,h,v[u],i),u=`checked`,g!=null&&g!=e[u]&&ga(e,u,g,v[u],i))}return e}function Ca(e,t,n){try{if(typeof e==`function`){var r=typeof e.__u==`function`;r&&e.__u(),r&&t==null||(e.__u=e(t))}else e.current=t}catch(e){J.__e(e,n)}}function wa(e,t,n){var r,i;if(J.unmount&&J.unmount(e),(r=e.ref)&&(r.current&&r.current!=e.__e||Ca(r,null,t)),(r=e.__c)!=null){if(r.componentWillUnmount)try{r.componentWillUnmount()}catch(e){J.__e(e,t)}r.__P=null}if(r=e.__k)for(i=0;i<r.length;i++)r[i]&&wa(r[i],t,n||typeof e.type!=`function`);n||na(e.__e),e.__e&&e.__e.__l&&(e.__e.__l=null),e.__e=e.__c=e.__=null}function Ta(e,t,n){return this.constructor(e,n)}function Ea(e,t){var n,r,i,a;t==document&&(t=document.documentElement),J.__&&J.__(e,t),r=(n=!!(e&&32&e.__u))?null:t.__k,e=t.__k=ra(aa,null,[e]),i=[],a=[],va(t,e,r||Zi,Zi,t.namespaceURI,r?null:t.firstChild?ea.call(t.childNodes):null,i,r?r.__e:t.firstChild,n,a,t.ownerDocument),ba(i,e,a)}function Da(e,t){e.__u|=32,Ea(e,t)}J={__e:function(e,t,n,r){for(var i,a,o;t=t.__;)if((i=t.__c)&&!(1&i.__g)){i.__g|=4;try{if((a=i.constructor)&&a.getDerivedStateFromError!=null&&(i.setState(a.getDerivedStateFromError(e)),o=8&i.__g),i.componentDidCatch!=null&&(i.componentDidCatch(e,r||{}),o=8&i.__g),o)return void(i.__g|=2)}catch(t){e=t}}throw Gi=0,e}},Hi=0,oa.prototype.setState=function(e,t){var n=this.__s!=null&&this.__s!=this.state?this.__s:this.__s=ta({},this.state);typeof e==`function`&&(e=e(ta({},n),this.props)),e&&ta(n,e),e!=null&&this.__v&&(t&&this._sb.push(t),la(this))},oa.prototype.forceUpdate=function(e){this.__v&&(this.__g|=4,e&&this.__h.push(e),la(this))},oa.prototype.render=aa,Ui=[],Gi=0,Ki=function(e,t){return e.__v.__b-t.__v.__b},qi=/(PointerCapture)$|Capture$/i,Ji=0,Yi=_a(!1),Xi=_a(!0);var Oa=0;Array.isArray;function Y(e,t,n,r,i,a){t||={};var o,s,c=t;if(`ref`in c&&typeof e!=`function`)for(s in c={},t)s==`ref`?o=t[s]:c[s]=t[s];var l={type:e,props:c,key:n,ref:o,__k:null,__:null,__b:0,__e:null,__c:null,constructor:void 0,__v:--Oa,__i:-1,__u:0,__source:i,__self:a};return J.vnode&&J.vnode(l),l}var ka=16,Aa=16,ja={};function Ma({name:e,remappedFrom:t,token:n,width:r,height:i,viewBox:a,label:o,alignCapitals:s=!1}){"use no memo";let c=`#${e.replace(/^#/,``)}`,{width:l,height:u,viewBox:d}=ja[e]??{width:ka,height:Aa},f=r??l,p=i??u,m=a??d??`0 0 ${l} ${u}`;return Y(`svg`,{"data-icon-name":t??e,"data-icon-token":n,"data-align-capitals":s,...o==null?{"aria-hidden":!0}:{"aria-label":o,role:`img`},viewBox:m,width:f,height:p,children:Y(`use`,{href:c})})}var Na=e=>e!==void 0&&/\s/.test(e),Pa=(e,t)=>{let n=t=>Na(e[t-1])||Na(e[t]);if(!n(t))return t;for(let r=1;r<e.length;r++){let i=t-r;if(i>0&&!n(i))return i;let a=t+r;if(a<e.length&&!n(a))return a}return t},Fa=e=>Pa(e,Math.ceil(e.length/2)),Ia=e=>{if(e.length<2)return[e,``];let t=Fa(e);return[e.slice(0,t),e.slice(t)]},La=e=>{if(e.length<4)return[e,``];let t=e.lastIndexOf(`.`)+1,n=e.length-t>10,r=t>=1&&!n?t:Fa(e);return[e.slice(0,r),e.slice(r)]},Ra=e=>{if(e.length<4)return[e,``];let t=e.lastIndexOf(`/`)+1,n=e.length-t>25,r=t>=1&&!n?t:Math.ceil(e.length/2);return[e.slice(0,r),e.slice(r)]},za=(e,{splitIndex:t}={})=>{if(typeof t!=`number`){let t=Math.ceil(e.length/2);return[e.slice(0,t),e.slice(t)]}return[e.slice(0,t),e.slice(t)]},Ba=(e,{splitOffset:t}={})=>{if(typeof t!=`number`||t<=0||t>=e.length){let t=Math.ceil(e.length/2);return[e.slice(0,t),e.slice(t)]}let n=e.length-t;return[e.slice(0,n),e.slice(n)]},Va=(e,{splitOffset:t}={})=>{if(typeof t!=`number`||t<=0||t>=e.length){let t=Math.ceil(e.length/2);return[e.slice(0,t),e.slice(t)]}let n=t;return[e.slice(0,n),e.slice(n)]},Ha=/[\u0590-\u08ff\ufb1d-\ufdff\ufe70-\ufefc\u{10800}-\u{10fff}\u{1e800}-\u{1efff}]/u,Ua=e=>e!==void 0&&/\p{L}/u.test(e)&&Ha.test(e),Wa=(e,t)=>{let n=t-1;for(;n>=0&&!/\p{L}/u.test(e[n]);)n--;let r=t;for(;r<e.length&&!/[\p{L}\p{N}]/u.test(e[r]);)r++;return Ua(e[n])&&r<e.length&&(Ua(e[r])||/\p{N}/u.test(e[r]))};function Ga({children:e,marker:t,variant:n=`default`}){"use no memo";return Y(`div`,{"aria-hidden":!0,"data-truncate-marker-cell":!0,children:Y(`div`,{"data-truncate-marker":!0,children:typeof t==`function`?t({children:e}):n===`fade`?Y(`span`,{"data-truncate-fade":!0}):t})})}function Ka(e){"use no memo";let{mode:t,children:n,dir:r}=e;return Y(`div`,{children:[Y(`div`,{"data-truncate-content":`visible`,dir:r,children:t===`fruncate`?Y(`span`,{children:n}):n}),Y(`div`,{"data-truncate-content":`overflow`,dir:r,"aria-hidden":!0,children:t===`fruncate`?Y(`span`,{children:n}):n})]})}function qa({children:e,mode:t=`truncate`,marker:n=`…`,variant:r=`default`,contentDir:i,...a}){"use no memo";let o=Y(Ka,{mode:t,dir:i,children:e},`content`),s=Y(Ga,{marker:n,mode:t,variant:r},`marker`),c=Y(`div`,{"data-truncate-fill":!0},`fill`);return Y(`div`,{"data-truncate-container":t,"data-truncate-variant":r,...a,children:Y(`div`,{"data-truncate-grid":!0,children:t===`truncate`?[o,s]:[s,o,c]})})}function Ja({children:e,...t}){"use no memo";return Y(qa,{mode:`truncate`,...t,children:e})}function Ya({children:e,...t}){"use no memo";return Y(qa,{mode:`fruncate`,...t,children:e})}function Xa({children:e,contents:t,priority:n=`end`,split:r=`center`,minimumLength:i=12,className:a,style:o,...s}){"use no memo";let c=null,l=null;if(Array.isArray(t)){if(t.length!==2)return console.error(`MiddleTruncate: contents must be an array of two items`),null;c=Y(Ja,{...s,children:t[0]}),l=Y(Ya,{...s,children:t[1]})}else{if(typeof e!=`string`)return console.error(`MiddleTruncate: children must be a string`),null;if(e.length===0)return Y(`div`,{className:a,style:o});if(e.length<i)return Y(n===`end`?Ya:Ja,{...s,className:a,style:o,children:e});let t=null,u=null,d=null;if(typeof r==`string`)r===`center`?t=Ia:r===`extension`?t=La:r===`leaf-path`&&(t=Ra);else if(typeof r==`number`)t=za,u=r;else if(Array.isArray(r)){let[e,n]=r;d=n,e===`last`?t=Ba:e===`first`&&(t=Va)}else typeof r==`function`&&(t=r);t??=Ia;let[f,p]=t(e,{priority:n,variant:s.variant,splitIndex:typeof u==`number`?u:void 0,splitOffset:typeof d==`number`?d:void 0});if(Wa(e,f.length))return Y(Ja,{...s,className:a,style:o,contentDir:`auto`,children:e});let m=f.length>=p.length,h=n===`equal`&&!m,g=n===`equal`&&m,_={},v={};h&&(_.marker=``),g&&(v.marker=``),c=Y(Ja,{...s,..._,children:f}),l=Y(Ya,{...s,...v,children:p})}return Y(`div`,{"data-truncate-group-container":`middle`,className:a,style:o,children:[Y(`div`,{"data-truncate-segment-priority":n===`start`||n===`equal`?`1`:`2`,children:c}),Y(`div`,{"data-truncate-segment-priority":n===`end`||n===`equal`?`1`:`2`,children:l})]})}var Za={endIndex:-1,startIndex:-1};function Qa(e,t,n){return Math.min(Math.max(e,t),n)}function $a(e,t){return e<0||t<e?Za:{endIndex:t,startIndex:e}}function eo(e){return e.startIndex<0||e.endIndex<e.startIndex}function to(e,t){return eo(e)?0:(e.endIndex-e.startIndex+1)*t}function no(e,t,n){if(t<=0)return-1;let r=t*n;return e<=0?0:e>=r?t:Math.floor(e/n)}function ro(e,t,n){return t<=0||e<=0?-1:e>=t*n?t-1:Math.ceil(e/n)-1}function io(e){let t=new Map;return e.forEach((e,n)=>{if(e.kind!==`directory`||!e.isExpanded)return;let r=e.ancestorPaths.length,i=t.get(r);i==null?t.set(r,[n]):i.push(n)}),t}function ao(e,t){let n=0,r=e.length-1,i=-1;for(;n<=r;){let a=Math.floor((n+r)/2),o=e[a];if(o==null)break;o<=t?(i=a,n=a+1):r=a-1}return i}function oo(e){let t=new Map,n=[];for(let r=0;r<e.length;r+=1){let i=e[r];if(i==null)continue;let a=i.kind===`directory`&&i.isExpanded?[...i.ancestorPaths,i.path]:i.ancestorPaths,o=0;for(;o<n.length&&o<a.length&&n[o]===a[o];)o+=1;for(let e=n.length-1;e>=o;--e){let i=n[e];i!=null&&t.set(i,r-1)}n.length=o;for(let e=o;e<a.length;e+=1){let t=a[e];t!=null&&n.push(t)}}let r=e.length-1;for(let e of n)t.set(e,r);return t}function so(e,t,n){if(e.length===0||t<=0)return[];let r=oo(e),i=io(e),a=[];for(let r=0;r<e.length;r+=1){let o=i.get(r);if(o==null||o.length===0)break;let s=t+r*n,c=ao(o,Math.min(e.length-1,Math.floor(s/n))),l=null;for(;c>=0;){let t=o[c],n=t==null?null:e[t]??null;if(n!=null&&(r===0||n.ancestorPaths[r-1]===a[r-1]?.path)){l=n;break}--c}if(l==null)break;a.push(l)}return a.map((i,a)=>{let o=a*n,s=(r.get(i.path)??e.length-1)+1;if(s>=e.length)return{row:i,top:o};let c=s*n-t;return{row:i,top:Math.min(o,c-n)}}).filter(e=>e.top+n>0)}function co(e,t){let n=t.totalRowCount??e.length,r=n*t.itemHeight,i=Math.max(0,t.viewportHeight),a=Math.max(0,Math.floor(t.overscan)),o=Math.max(0,r-i),s=Qa(t.scrollTop,0,o),c=t.stickyRows??so(e,s,t.itemHeight),l=c.reduce((e,n)=>Math.max(e,n.top+t.itemHeight),0),u=Math.min(r,s+l),d=Math.max(0,i-l),f=Math.max(0,r-u),p=no(s,n,t.itemHeight),m=no(u,n,t.itemHeight),h=l<=0||p<0||p>=n?-1:p,g=h===-1?-1:Math.min(n-1,m-1),_=h===-1||g<h?0:g-h+1,v=d<=0||m>=n?Za:$a(m,ro(u+d,n,t.itemHeight)),y=g+1,b=eo(v)?Za:$a(Math.max(y,v.startIndex-a),Math.min(n-1,v.endIndex+a)),x=to(b,t.itemHeight);return{occlusion:{firstOccludedIndex:h,lastOccludedIndex:g,occludedCount:_},physical:{itemHeight:t.itemHeight,maxScrollTop:o,overscan:a,scrollTop:s,totalHeight:r,totalRowCount:n,viewportHeight:i},projected:{contentHeight:f,paneHeight:d,paneTop:u},sticky:{height:l,rows:c},visible:v,window:{endIndex:b.endIndex,height:x,offsetTop:eo(b)?0:b.startIndex*t.itemHeight,startIndex:b.startIndex}}}var lo={added:`A`,deleted:`D`,ignored:null,modified:`M`,renamed:`R`,untracked:`U`};function uo(e){return e.current?!0:(e.current=!0,!1)}function fo(e){let{currentScrollTop:t,focusedIndex:n,itemHeight:r,topInset:i=0,viewportHeight:a}=e;if(n<0)return null;let o=Math.max(0,i),s=n*r,c=s+r;if(s<t+o){let e=Math.max(0,s-o);return e===t?null:e}if(c>t+a){let e=c-a;return e===t?null:e}return null}function po(e){let{currentScrollTop:t,focusedIndex:n,itemHeight:r,offset:i,topInset:a=0,totalHeight:o,viewportHeight:s}=e;if(i===`nearest`)return fo({currentScrollTop:t,focusedIndex:n,itemHeight:r,topInset:a,viewportHeight:s});if(n<0)return null;let c=Math.max(0,a),l=n*r,u=Math.max(0,s-c),d=i===`center`?c+Math.max(0,(u-r)/2):c,f=Math.max(0,o-s),p=Math.max(0,Math.min(l-d,f));return p===t?null:p}function mo(e){let{currentScrollTop:t,focusedIndex:n,itemHeight:r,targetViewportOffset:i,totalHeight:a,viewportHeight:o}=e;if(n<0)return null;let s=Math.max(0,i),c=n*r,l=c+r,u=t+s,d=t+o;if(c>=u&&l<=d)return null;let f=Math.max(0,a-o),p=Math.max(0,Math.min(c-s,f));return p===t?null:p}function ho(e){if(e==null||!e.isConnected||e===document.body||e===document.documentElement)return!1;e.focus({preventScroll:!0});let t=e.getRootNode();return t instanceof ShadowRoot?t.activeElement===e:document.activeElement===e}function go(e){let t=e.getRootNode();if(t instanceof ShadowRoot){let e=t.activeElement;return e instanceof HTMLElement?e:null}let n=document.activeElement;return n instanceof HTMLElement&&e.contains(n)?n:null}function _o(e,t){if(e==null)return t;let n=e.getBoundingClientRect().height;return n>0?n:e.clientHeight>0?e.clientHeight:t}function vo(e,t){return e!=null&&e>0?e:t}function yo(e){let t=e.borderBoxSize,n=Array.isArray(t)?t[0]:t;return n!=null&&Number.isFinite(n.blockSize)&&n.blockSize>0?n.blockSize:e.contentRect.height>0?e.contentRect.height:null}function bo(e,t,n,r,i=0){let a=fo({currentScrollTop:e.scrollTop,focusedIndex:t,itemHeight:n,topInset:i,viewportHeight:r});return a!=null&&(e.scrollTop=a,!0)}function xo(e,t,n,r,i,a,o=0){let s=po({currentScrollTop:e.scrollTop,focusedIndex:t,itemHeight:n,offset:a,topInset:o,totalHeight:i,viewportHeight:r});return s!=null&&(e.scrollTop=s,!0)}function So(e,t,n,r,i,a){let o=mo({currentScrollTop:e.scrollTop,focusedIndex:t,itemHeight:n,targetViewportOffset:a,totalHeight:i,viewportHeight:r});return o!=null&&(e.scrollTop=o,!0)}function Co(e,t,n,r){return n.end<n.start?null:e<n.start?-t:e>n.end?r:null}function wo(e){let{renamingPath:t,previousRenamingPath:n,hasRenderedInput:r}=e;return t==null?`reset`:r?n===t?`ignore`:`focus-input`:`reveal-canonical`}function To({ariaLabel:e,isFlattened:t=!1,ref:n,value:r,onBlur:i,onInput:a}){return Y(`input`,{ref:n,"data-item-rename-input":!0,...t?{"data-item-flattened-rename-input":!0}:{},"aria-label":e,value:r,onBlur:i,onInput:a,onClick:e=>e.stopPropagation(),onMouseDown:e=>e.stopPropagation(),onPointerDown:e=>e.stopPropagation()})}function Eo(e){let{row:t,mode:n,targetPath:r,ariaLabel:i,domId:a,isParked:o,itemHeight:s,features:c,state:l,extraStyle:u}=e,d=n===`sticky`,f=t.ancestorPaths.at(-1)??``,p={};return l.isFocusRinged&&(p[`data-item-focused`]=!0),t.isSelected&&(p[`data-item-selected`]=!0),l.isContextHovered&&(p[`data-item-context-hover`]=`true`),l.isDragTarget&&(p[`data-item-drag-target`]=!0),l.isDragging&&(p[`data-item-dragging`]=!0),l.effectiveGitStatus!=null&&(p[`data-item-git-status`]=l.effectiveGitStatus),l.containsGitChange&&(p[`data-item-contains-git-change`]=`true`),{"aria-expanded":!d&&t.kind===`directory`?t.isExpanded:void 0,"aria-haspopup":c.contextMenuEnabled?`menu`:void 0,"aria-label":i,"aria-level":d?void 0:t.level+1,"aria-posinset":d?void 0:t.posInSet+1,"aria-selected":d?void 0:t.isSelected?`true`:`false`,"aria-setsize":d?void 0:t.setSize,"data-file-tree-sticky-path":d?r:void 0,"data-file-tree-sticky-row":d?`true`:void 0,"data-item-context-menu-button-visibility":c.actionLaneEnabled?c.contextMenuButtonVisibility:void 0,"data-item-context-menu-trigger-mode":c.contextMenuEnabled?c.contextMenuTriggerMode:void 0,"data-item-has-context-menu-action-lane":c.actionLaneEnabled?`true`:void 0,"data-item-has-git-lane":c.gitLaneActive?`true`:void 0,"data-item-parent-path":f.length>0?f:void 0,"data-item-parked":o?`true`:void 0,"data-item-path":r,"data-item-type":t.kind===`directory`?`folder`:`file`,"data-type":`item`,id:d?void 0:a,role:d?void 0:`treeitem`,style:{minHeight:`${s}px`,...u},tabIndex:!d&&t.isFocused?0:-1,...p}}function Do(e){let{event:t,mode:n,isDirectory:r}=e,i=t.ctrlKey||t.metaKey,a=t.shiftKey||i,o=t.shiftKey?{additive:i,kind:`range`}:i?{kind:`toggle`}:{kind:`single`};return{closeSearch:!1,revealCanonical:n===`sticky`,selection:o,toggleDirectory:!a&&r}}var Oo,X,ko,Ao,jo=Object.is,Mo=0,No=[],Z=J,Po=Z.__b,Fo=Z.__r,Io=Z.diffed,Lo=Z.__c,Ro=Z.unmount,zo=Z.__;function Bo(e,t){Z.__h&&Z.__h(X,e,Mo||t),Mo=0;var n=X.__H||(X.__H={__:[],__h:[]});return e>=n.__.length&&n.__.push({}),n.__[e]}function Vo(e){return Mo=1,Ho(Qo,e)}function Ho(e,t,n){var r=Bo(Oo++,2);if(r.t=e,!r.__c&&(r.__=[n?n(t):Qo(void 0,t),function(e){var t=r.__N?r.__N[0]:r.__[0],n=r.t(t,e);jo(t,n)||(r.__N=[n,r.__[1]],r.__c.setState({}))}],r.__c=X,!X.__f)){var i=function(e,t,n){if(!r.__c.__H)return!0;var i=r.__c.__H.__.filter(function(e){return!!e.__c});if(i.every(function(e){return!e.__N}))return!a||a.call(this,e,t,n);var o=r.__c.props!==e;return i.forEach(function(e){if(e.__N){var t=e.__[0];e.__=e.__N,e.__N=void 0,jo(t,e.__[0])||(o=!0)}}),a&&a.call(this,e,t,n)||o};X.__f=!0;var a=X.shouldComponentUpdate,o=X.componentWillUpdate;X.componentWillUpdate=function(e,t,n){if(4&this.__g){var r=a;a=void 0,i(e,t,n),a=r}o&&o.call(this,e,t,n)},X.shouldComponentUpdate=i}return r.__N||r.__}function Uo(e,t){var n=Bo(Oo++,3);!Z.__s&&Zo(n.__H,t)&&(n.__=e,n.u=t,X.__H.__h.push(n))}function Wo(e,t){var n=Bo(Oo++,4);!Z.__s&&Zo(n.__H,t)&&(n.__=e,n.u=t,X.__h.push(n))}function Q(e){return Mo=5,Go(function(){return{current:e}},[])}function Go(e,t){var n=Bo(Oo++,7);return Zo(n.__H,t)&&(n.__=e(),n.__H=t,n.__h=e),n.__}function $(e,t){return Mo=8,Go(function(){return e},t)}function Ko(){for(var e;e=No.shift();)if(e.__P&&e.__H)try{e.__H.__h.forEach(Yo),e.__H.__h.forEach(Xo),e.__H.__h=[]}catch(t){e.__H.__h=[],Z.__e(t,e.__v)}}Z.__b=function(e){X=null,Po&&Po(e)},Z.__=function(e,t){e&&t.__k&&t.__k.__m&&(e.__m=t.__k.__m),zo&&zo(e,t)},Z.__r=function(e){Fo&&Fo(e),Oo=0;var t=(X=e.__c).__H;t&&(ko===X?(t.__h=[],X.__h=[],t.__.forEach(function(e){e.__N&&(e.__=e.__N),e.u=e.__N=void 0})):(t.__h.forEach(Yo),t.__h.forEach(Xo),t.__h=[],Oo=0)),ko=X},Z.diffed=function(e){Io&&Io(e);var t=e.__c;t&&t.__H&&(t.__H.__h.length&&(No.push(t)!==1&&Ao===Z.requestAnimationFrame||((Ao=Z.requestAnimationFrame)||Jo)(Ko)),t.__H.__.forEach(function(e){e.u&&(e.__H=e.u),e.u=void 0})),ko=X=null},Z.__c=function(e,t){t.some(function(e){try{e.__h.forEach(Yo),e.__h=e.__h.filter(function(e){return!e.__||Xo(e)})}catch(n){t.some(function(e){e.__h&&=[]}),t=[],Z.__e(n,e.__v)}}),Lo&&Lo(e,t)},Z.unmount=function(e){Ro&&Ro(e);var t,n=e.__c;n&&n.__H&&(n.__H.__.forEach(function(e){try{Yo(e)}catch(e){t=e}}),n.__H=void 0,t&&Z.__e(t,n.__v))};var qo=typeof requestAnimationFrame==`function`;function Jo(e){var t,n=function(){clearTimeout(r),qo&&cancelAnimationFrame(t),setTimeout(e)},r=setTimeout(n,35);qo&&(t=requestAnimationFrame(n))}function Yo(e){var t=X,n=e.__c;typeof n==`function`&&(e.__c=void 0,n()),X=t}function Xo(e){var t=X;e.__c=e.__(),X=t}function Zo(e,t){return!e||e.length!==t.length||t.some(function(t,n){return!jo(t,e[n])})}function Qo(e,t){return typeof t==`function`?t(e):t}function $o(e,t=null,n=null){"use no memo";let r=e.flattenedSegments;return r==null||r.length===0?t??e.name:Y(`span`,{"data-item-flattened-subitems":!0,children:r.map((e,i)=>{let a=i===r.length-1;return Y(aa,{children:[Y(`span`,{"data-item-flattened-subitem":e.path,"data-item-flattened-subitem-drag-target":n===e.path?`true`:void 0,children:a&&t!=null?t:Y(Ja,{children:e.name})}),i<r.length-1?` / `:``]},e.path)})})}function es(e){return e.isFlattened?e.flattenedSegments?.findLast(e=>e.isTerminal)?.path??e.path:e.path}function ts(e){let t=e.flattenedSegments;return t==null||t.length===0?e.name:t.map(e=>e.name).join(` / `)}function ns(e,t,n,r){return e.map((e,i)=>{let a=i*n,o=e.subtreeEndIndex+1;if(o>=r)return{row:e.row,top:a};let s=o*n-t;return{row:e.row,top:Math.min(a,s-n)}}).filter(e=>e.top+n>0)}function rs({controller:e,itemHeight:t,overscan:n,scrollTop:r,stickyFolders:i,viewportHeight:a}){let o=e.getVisibleCount(),s=i&&o>0?e.getStickyRowCandidates(r,t):[],c=s==null&&i&&o>0?e.getVisibleRows(0,o-1):[],l=co(c,{itemHeight:t,overscan:n,scrollTop:r,stickyRows:s==null?void 0:ns(s,r,t,o),totalRowCount:o,viewportHeight:a}),u=i&&r<=0&&o>0?e.getStickyRowCandidates(1,t):[],d=u!=null&&r<=0?ns(u,1,t,o):i&&r<=0&&c.length>0?so(c,1,t):l.sticky.rows;return{overlayHeight:d.reduce((e,n)=>Math.max(e,n.top+t),0),overlayRows:d,snapshot:l,visibleRows:c}}var is=400,as=40,os=18;function ss(e,t,n){let r=e,i=document.elementFromPoint?.bind(document)??null,a=r.elementFromPoint?.(t,n)??i?.(t,n)??null;return e instanceof ShadowRoot&&(a==null||!e.contains(a))?cs(e,t,n):a instanceof HTMLElement?a:null}function cs(e,t,n){let r=Array.from(e.querySelectorAll(`[data-type="item"], [data-item-flattened-subitem]`));for(let e=r.length-1;e>=0;e--){let i=r[e],a=i.getBoundingClientRect();if(t>=a.left&&t<=a.right&&n>=a.top&&n<=a.bottom)return i}return null}function ls(e){let t=e?.closest?.(`[data-type="item"]`);if(!(t instanceof HTMLElement))return null;let n=t.dataset.itemPath??null;if(n==null)return null;let r=e?.closest?.(`[data-item-flattened-subitem]`),i=r instanceof HTMLElement?r.getAttribute(`data-item-flattened-subitem`)??null:null;if(i!=null&&i.endsWith(`/`))return{directoryPath:i,flattenedSegmentPath:i,hoveredPath:n,kind:`directory`};if(t.dataset.itemType===`folder`)return{directoryPath:n,flattenedSegmentPath:null,hoveredPath:n,kind:`directory`};let a=t.dataset.itemParentPath??null;return a==null||a.length===0?{directoryPath:null,flattenedSegmentPath:null,hoveredPath:n,kind:`root`}:{directoryPath:a,flattenedSegmentPath:null,hoveredPath:n,kind:`directory`}}function us(e){let t=e.cloneNode(!0);return t.removeAttribute(`id`),t.dataset.fileTreeDragPreview=`true`,t.setAttribute(`aria-hidden`,`true`),t.tabIndex=-1,Object.assign(t.style,{boxShadow:`0 4px 12px rgba(0, 0, 0, 0.15)`,left:`0px`,margin:`0`,pointerEvents:`none`,position:`fixed`,top:`0px`,willChange:`transform`,zIndex:`10000`}),t}function ds(){return navigator.vendor!==`Apple Computer, Inc.`}function fs(e,t){let n=e-t.top;if(n<as)return-Math.ceil((as-Math.max(0,n))/as*os);let r=t.bottom-e;return r<as?Math.ceil((as-Math.max(0,r))/as*os):0}function ps(e,t,n){if(e!=null){let t=lo[e];return t==null?null:{text:t,title:n.gitStatusTitles[e]}}return t?{icon:{name:`file-tree-icon-dot`,width:6,height:6},title:n.containsGitStatusTitle}:null}function ms(e,t,n){if(t==null||t.size===0)return null;let r=[];for(let i=e.length-1;i>=0;--i){let a=e[i],o=n.get(a);if(o!=null){for(let e of r)n.set(e,o);return o?`ignored`:null}if(t.has(a)){n.set(a,!0);for(let e of r)n.set(e,!0);return`ignored`}r.push(a)}for(let e of r)n.set(e,!1);return null}function hs(e){return e!=null&&`toggle`in e}function gs(e){return e.code===`Space`||e.key===` `||e.key===`Spacebar`}function _s(e){return e.key.length===1&&/^[\p{L}\p{N}]$/u.test(e.key)&&!e.ctrlKey&&!e.metaKey&&!e.altKey}function vs(e){return e==null?``:`[data-item-section="spacing-item"][data-ancestor-path="${e.replaceAll(`\\`,`\\\\`).replaceAll(`"`,`\\"`)}"] { opacity: 1; }`}function ys(e){return e.shiftKey&&e.key===`F10`||e.key===`ContextMenu`}function bs(e,t){return t&&ys(e)||(e.ctrlKey||e.metaKey)&&gs(e)?!0:e.key===`ArrowDown`||e.key===`ArrowLeft`||e.key===`ArrowRight`||e.key===`ArrowUp`}var xs=new Set([`ArrowDown`,`ArrowLeft`,`ArrowRight`,`ArrowUp`,`End`,`Home`,`PageDown`,`PageUp`]);function Ss(e){for(let t of e.composedPath())if(t instanceof HTMLElement&&(t.dataset.fileTreeContextMenuRoot===`true`||t.dataset.type===`context-menu-anchor`||t.dataset.type===`context-menu-trigger`||t.getAttribute(`slot`)===`context-menu`))return!0;return!1}function Cs(e){return{bottom:e.bottom,height:e.height,left:e.left,right:e.right,top:e.top,width:e.width,x:e.x,y:e.y}}function ws(e,t){return{bottom:t,height:0,left:e,right:e,top:t,width:0,x:e,y:t}}function Ts(e,t){if(e==null)return t.offsetTop;let n=t.getBoundingClientRect(),r=e.getBoundingClientRect();return n.top-r.top}function Es(e,t,n){n==null?e.delete(t):e.set(t,n)}function Ds(e,t,n){if(e==null)return null;let r=t.get(e)??null;if(r!=null)return r;let i=n.get(e)??null;return i?.dataset.itemParked===`true`?null:i}function Os(e){if(e==null)return[];let t=[];for(let n of e.querySelectorAll(`button[data-file-tree-sticky-row="true"]`)){if(!(n instanceof HTMLElement))continue;let e=n.dataset.fileTreeStickyPath;e!=null&&t.push(e)}return t}function ks(e,t){if(e==null||t==null)return null;for(let n of e.querySelectorAll(`button[data-item-focused="true"][data-item-parked="true"]`))if(n instanceof HTMLElement&&n.dataset.itemPath===t)return n;return null}function As(e,t,n,r,i,a,o){let s=Math.max(0,a-i),c=t?.getBoundingClientRect()??null,l=c==null||n==null?null:n.getBoundingClientRect().top-c.top,u=ks(e,r),d=c==null||u==null?null:u.getBoundingClientRect().top-c.top;return Math.max(0,Math.min(d??Math.max(l??0,s),Math.max(0,o-i)))}function js(e,t){return{kind:e.kind,name:ts(e),path:t}}function Ms(e){return e==null?void 0:`${e}__tree`}function Ns(e,t,n){if(e!=null)return`${e}__focused-item-${encodeURIComponent(t)}${n?`__parked`:``}`}function Ps(e){return e===`file-tree-icon-chevron`||e===`file-tree-icon-dot`||e===`file-tree-icon-file`||e===`file-tree-icon-lock`}function Fs(e,t){if(e==null)return null;if(`text`in e)return e.parts==null?Y(`span`,{title:e.title,children:e.text}):Y(`span`,{title:e.title,children:e.parts.map((e,t)=>Y(`span`,{style:{color:e.color},children:e.text},t))});let n=typeof e.icon==`string`?Ps(e.icon)?t(e.icon):{name:e.icon}:Ps(e.icon.name)?(()=>{let n=t(e.icon.name),{name:r,...i}=e.icon;return{...n,...i}})():e.icon;return Y(`span`,{title:e.title,children:Y(Ma,{...n})})}function Is(e){e!=null&&ho(e.querySelector(`button:not([disabled]), [href], input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])`)??e)}function Ls(e,t,{actionLaneEnabled:n=!1,customDecoration:r=null,decorationLaneEnabled:i=!1,dragTargetFlattenedSegmentPath:a=null,gitDecoration:o=null,gitLaneActive:s=!1,renameInput:c=null,showDecorativeActionAffordance:l=!1}={}){let u=es(e);return Y(aa,{children:[e.depth>0?Y(`div`,{"data-item-section":`spacing`,children:Array.from({length:e.depth}).map((t,n)=>Y(`div`,{"data-item-section":`spacing-item`,"data-ancestor-path":e.ancestorPaths[n]},n))}):null,Y(`div`,{"data-item-section":`icon`,children:e.kind===`directory`?Y(Ma,{...t(`file-tree-icon-chevron`)}):Y(Ma,{...t(`file-tree-icon-file`,u)})}),Y(`div`,{"data-item-section":`content`,children:e.isFlattened?$o(e,c,a):c??Y(Xa,{minimumLength:5,split:`extension`,children:e.name})}),i?Y(`div`,{"data-item-section":`decoration`,children:r==null?null:Fs(r,t)}):null,s?Y(`div`,{"data-item-section":`git`,children:Fs(o,t)}):null,n?Y(`div`,{"data-item-section":`action`,children:l?Y(`span`,{"aria-hidden":`true`,"data-item-action-affordance":`decorative`,children:Y(Ma,{...t(`file-tree-icon-ellipsis`)})}):null}):null]})}function Rs(e,t,n,r={}){let{controller:i,renameView:a,visualFocusPath:o,contextHoverPath:s,draggedPathSet:c,dragTarget:l,dragAndDropEnabled:u,shouldSuppressContextMenu:d,handleRowDragStart:f,handleRowDragEnd:p,handleRowTouchStart:m,instanceId:h,itemHeight:g,gitStatusByPath:_,ignoredGitDirectories:v,ignoredInheritanceCache:y,directoriesWithGitChanges:b,gitLaneActive:x,labels:S,contextMenuEnabled:C,contextMenuTriggerMode:w,contextMenuButtonTriggerEnabled:ee,contextMenuButtonVisibility:T,contextMenuRightClickEnabled:E,registerRenameInput:D,registerButton:O,resolveIcon:k,renderDecorationForRow:te,openContextMenuForRow:A,onRowClick:ne,onKeyDown:re}=e,j=es(t),{isParked:ie=!1,mode:ae=`flow`,style:oe}=r,se=ae===`sticky`,ce=_?.get(j)??null??ms(t.ancestorPaths,v,y),le=t.kind===`directory`&&(b?.has(j)??!1),ue=te(t,j),de=ps(ce,le,S),fe=C&&ee,pe=ue!=null||x||fe,me=fe&&T===`always`,he=a.getPath()===j,ge=he?a.getValue():``,_e=se||!he?null:Y(To,{ref:D,ariaLabel:S.renameItem(ts(t)),isFlattened:t.isFlattened,value:ge,onBlur:()=>{a.commit()},onInput:e=>{a.setValue(e.currentTarget.value)}}),ve=Ls(t,k,{actionLaneEnabled:fe,customDecoration:ue,decorationLaneEnabled:pe,dragTargetFlattenedSegmentPath:l?.flattenedSegmentPath??null,gitDecoration:de,gitLaneActive:x,renameInput:_e,showDecorativeActionAffordance:me}),ye={...Eo({ariaLabel:ts(t),domId:t.isFocused?Ns(h,j,ie):void 0,extraStyle:oe,features:{actionLaneEnabled:fe,contextMenuButtonVisibility:fe?T:null,contextMenuEnabled:C,contextMenuTriggerMode:C?w:null,gitLaneActive:x},isParked:ie,itemHeight:g,mode:ae,row:t,state:{containsGitChange:le,effectiveGitStatus:ce,isContextHovered:s===j,isDragTarget:l?.kind===`directory`&&l.directoryPath===j,isDragging:c?.has(j)===!0,isFocusRinged:t.isFocused&&o===j},targetPath:j}),key:n,onContextMenu:C||u?e=>{d()?e.preventDefault():C&&(e.preventDefault(),E&&(i.focusMountedPathFromInput(j),A(t,j,{anchorRect:ws(e.clientX,e.clientY),source:`right-click`})))}:void 0,onFocus:se?void 0:()=>{i.focusMountedPathFromInput(j)},onKeyDown:se?void 0:re,ref:e=>{O(j,e)}};return!se&&he?Y(`div`,{...ye,children:ve}):Y(`button`,{...ye,type:`button`,draggable:u&&!ie,onDragEnd:u&&!ie?p:void 0,onDragStart:u&&!ie?e=>{f(e,t,j)}:void 0,onMouseDown:e=>{(se||i.isSearchOpen())&&e.preventDefault()},onTouchStart:u&&!ie?e=>{m(e,t,j)}:void 0,onClick:e=>{ne(e,t,j,ae)},children:ve})}function zs(e,t,n){return t.end<t.start?[]:e.controller.getVisibleRows(t.start,t.end).filter(e=>!n.has(es(e))).map((n,r)=>Rs(e,n,t.start+r))}function Bs({composition:e,controller:t,gitStatusByPath:n,ignoredGitDirectories:r,directoriesWithGitChanges:i,icons:a,instanceId:o,itemHeight:s=le,labels:c=ae,overscan:l=10,renamingEnabled:u=!1,renderRowDecoration:f,searchBlurBehavior:p=`close`,searchEnabled:m=!1,searchFakeFocus:h=!1,slotHost:g,stickyFolders:_=!1,initialViewportHeight:v=420}){"use no memo";let y=Q(null),b=Q(null),x=Q(!1),S=Q(null),C=Q(null),w=Q(null),D=Q(null),O=Q(null),k=Q(new Map),te=Q(new Map),A=Q(()=>{}),ne=Q(null),re=Q(0),j=Q(!1),ie=Q(null);ie.current!==t&&(j.current=!1,ie.current=t);let oe=Q(!1),se=Q(null),ce=Q(null),ue=Q(!1),de=Q(null),fe=Q(null),pe=Q(null),me=Q(null),he=Q(null),ge=Q(null),_e=Q(null),ve=Q(null),ye=Q(!1),be=Q(null),xe=Q(null),Se=Q(null),Ce=Q(null),we=Go(()=>new Map,[]),[,Te]=Vo(0),Ee=Q(!1),[De,Oe]=Vo(null),[ke,Ae]=Vo(null),[je,Me]=Vo(null),[Ne,Pe]=Vo(null),[Fe,Ie]=Vo(0),[M,Le]=Vo(null),Re=Q(M);Re.current=M;let ze=Q(0),Be=$((e,t)=>{let n=Re.current;return n!=null&&n.path===e&&n.source===t?n.token:(ze.current+=1,ze.current)},[]),Ve=Q(null),N=Q(null),He=Q(null),P=Q(null),Ue=Q(null),We=Q(!1),Ge=()=>{N.current=null,He.current=null,P.current=null},Ke=(e,t)=>{N.current=e,He.current=null,P.current=t==null?null:{path:e,scrollTop:t}},qe=(e,t)=>{N.current=null,He.current={path:e,viewportOffset:t},P.current=null},F=Q(p===`retain`&&t.isSearchOpen()),[Je,Ye]=Vo(h);Uo(()=>{h||Ye(!1)},[h]);let Xe=Q(!1),Ze=$(()=>{Xe.current=!0,Ye(e=>e&&!1)},[]),[Qe,$e]=Vo(()=>rs({controller:t,itemHeight:s,overscan:l,scrollTop:0,stickyFolders:_,viewportHeight:v})),[et,tt]=Vo(!1);Uo(()=>{tt(!0)},[]);let I=e?.contextMenu?.enabled===!0||e?.contextMenu?.render!=null||e?.contextMenu?.onOpen!=null||e?.contextMenu?.onClose!=null,nt=e?.contextMenu?.triggerMode??(I?`right-click`:`both`),rt=nt===`both`||nt===`button`,it=e?.contextMenu?.buttonVisibility??`when-needed`,at=nt===`both`||nt===`right-click`;Wo(()=>{let e=w.current;if(e==null)return;let t=e=>{if(!(e instanceof CustomEvent))return;let t=e.detail?.path??null;Ue.current=t,Ae(t),Pe(t==null?null:`pointer`)},n=e=>{if(!(e instanceof CustomEvent))return;let t=e.detail;We.current=t?.disabled===!0};return e.addEventListener(`file-tree-debug-set-context-menu-trigger`,t),e.addEventListener(`file-tree-debug-set-scroll-suppression`,n),()=>{e.removeEventListener(`file-tree-debug-set-context-menu-trigger`,t),e.removeEventListener(`file-tree-debug-set-scroll-suppression`,n)}},[]);let ot=$((e,t)=>{Es(k.current,e,t)},[]),st=$((e,t)=>{Es(te.current,e,t)},[]),ct=$(e=>{C.current=e},[]),lt=$(e=>Ds(e,te.current,k.current),[]),ut=n!=null||r!=null||i!=null,{resolveIcon:dt}=Go(()=>d(a),[a]),L=t[Si](),ft=L.getPath(),pt=ft!=null,mt=t.isSearchOpen(),ht=t.getSearchValue(),R=t.getFocusedPath(),z=t.getFocusedIndex(),gt=t.getScrollRequest(),_t=t.isDragAndDropEnabled(),vt=t.getDragSession(),yt=Go(()=>vt==null?null:new Set(vt.draggedPaths),[vt]),bt=vt?.target??null,xt=vt?.primaryPath??null,St=Ms(o),{overlayHeight:Ct,overlayRows:wt,snapshot:B,visibleRows:Tt}=Qe,V=B.physical.viewportHeight,Et=Go(()=>({end:B.window.endIndex,start:B.window.startIndex}),[B.window.endIndex,B.window.startIndex]),Dt=wt,Ot=B.sticky.rows,H=B.physical.totalHeight,kt=B.sticky.height,At=Go(()=>new Set(Ot.map(e=>es(e.row))),[Ot]),jt=z>=0&&z>=Et.start&&z<=Et.end,Mt=$((e,t)=>f?.({item:js(e,t),row:e})??null,[f]),Nt=$(e=>ho(e==null?null:k.current.get(e)??null)?!0:ho(w.current),[]),Pt=$(e=>{let n=t.focusNearestPath(e);Nt(n)},[t,Nt]),Ft=Q(Pt);Ft.current=Pt;let It=Q(!0),Lt=Q(()=>{}),Rt=$((t=!0,n)=>{let r=Re.current;r!=null&&(n==null||n===r.token)&&(It.current=It.current&&t,Le(null),e?.contextMenu?.onClose?.(),It.current&&Pt(r.path))},[e?.contextMenu,Pt]);Lt.current=Rt;let zt=$(e=>{let t=e==null?null:Ts(w.current,e);Me(e=>e===t?e:t)},[]),Bt=$((e,n,r)=>{let i=t.getItem(n);if(i==null)return;let a=lt(n);if(a?.dataset.fileTreeStickyRow===`true`){let e=D.current;Ke(n,e?.scrollTop??null),oe.current=!0,Oe(e=>e===n?e:n)}i.focus(),zt(a),It.current=!0;let o=r?.source??`keyboard`;Le({anchorRect:r?.anchorRect??null,item:js(e,n),path:n,source:o,token:Be(n,o)})},[t,lt,Be,zt]),Vt=$(e=>{if(u){if(t.isSearchOpen()){let e=D.current,t=_o(e,V);de.current=z<0||e==null?null:Math.max(0,Math.min(z*s-e.scrollTop,Math.max(0,t-s))),ue.current=!0}t.startRenaming(e)!==!1&&(Pe(`focus`),Te(e=>e+1))}},[t,z,s,u,V]),Ht=$((e,{restoreTreeFocus:n=!0,targetOffset:r=`live-overlay`}={})=>{let i=D.current;if(i==null)return!1;t.focusPath(e);let a=t.getFocusedIndex();if(a<0)return!1;let o=t.getVisibleRows(a,a)[0]??null;if(o==null)return!1;let c=_o(i,V),u=t.getVisibleCount()*s,d=r===`sticky-parents`?o.ancestorPaths.length*s:rs({controller:t,itemHeight:s,overscan:l,scrollTop:i.scrollTop,stickyFolders:_,viewportHeight:c}).snapshot.sticky.height;return oe.current=!0,So(i,a,s,c,u,d),A.current(),Ve.current=n?e:null,!0},[t,s,l,V,_]),Ut=()=>x.current===!0||Ce.current!=null||ye.current===!0,Wt=e=>typeof window.requestAnimationFrame==`function`?window.requestAnimationFrame(()=>{e()}):window.setTimeout(e,16),Gt=e=>{e!=null&&(typeof window.cancelAnimationFrame==`function`?window.cancelAnimationFrame(e):window.clearTimeout(e))},Kt=()=>{me.current!=null&&(clearTimeout(me.current),me.current=null),pe.current=null},qt=()=>{ge.current?.remove(),ge.current=null},Jt=()=>{Gt(fe.current),fe.current=null,he.current=null},Yt=e=>{let t=w.current?.getRootNode();t instanceof ShadowRoot?t.append(e):document.body.append(e)},U=()=>{ve.current?.(),ve.current=null,Ce.current!=null&&(clearTimeout(Ce.current),Ce.current=null),ye.current=!1,be.current=null,Se.current=null,xe.current!=null&&(xe.current.setAttribute(`draggable`,`true`),xe.current.style.removeProperty(`touch-action`),xe.current=null),qt(),Kt(),Jt(),_e.current=null},Xt=(e,n)=>{let r=w.current?.getRootNode(),i=ls(ss(r instanceof ShadowRoot?r:document,e,n));return t.setDragTarget(i),t.getDragSession()?.target??null},Zt=e=>{let n=t.getDragAndDropConfig()?.openOnDropDelay??800;if(e==null||e.kind!==`directory`||e.directoryPath==null||n<=0){Kt();return}let r=t.getItem(e.directoryPath),i=hs(r)?r:null;if(i==null||i.isExpanded()){Kt();return}let a=`${e.directoryPath}::${e.flattenedSegmentPath??``}`;pe.current!==a&&(Kt(),pe.current=a,me.current=setTimeout(()=>{let n=t.getDragSession()?.target;n?.kind===`directory`&&n.directoryPath===e.directoryPath&&n.flattenedSegmentPath===e.flattenedSegmentPath&&i.expand()},n))},Qt=()=>{fe.current=null;let e=he.current,n=D.current;if(e==null||n==null||t.getDragSession()==null)return;let r=n.getBoundingClientRect(),i=fs(e.clientY,r);if(i===0)return;let a=Math.max(0,n.scrollHeight-n.clientHeight),o=Math.max(0,Math.min(a,n.scrollTop+i));o!==n.scrollTop&&(n.scrollTop=o,A.current());let s=Xt(e.clientX,e.clientY);Zt(s),fe.current=Wt(Qt)},$t=(e,t)=>{he.current={clientX:e,clientY:t},fe.current??=Wt(Qt)},en=(e,n,r)=>{let i=e.currentTarget;if(i!=null){if(U(),qt(),Kt(),Jt(),t.startDrag(r)===!1)e.preventDefault();else if(_e.current=n,e.dataTransfer!=null&&(e.dataTransfer.effectAllowed=`move`,e.dataTransfer.dropEffect=`move`,e.dataTransfer.setData(`text/plain`,r),ds())){let t=us(i),n=i.getBoundingClientRect();Object.assign(t.style,{height:`${n.height}px`,opacity:`0.85`,transform:`translate3d(-9999px, 0px, 0)`,width:`${n.width}px`}),Yt(t),ge.current=t,e.dataTransfer.setDragImage(t,Math.max(0,e.clientX-n.left),Math.max(0,e.clientY-n.top))}}},tn=()=>{qt(),Kt(),Jt(),_e.current=null,t.cancelDrag()},nn=(e,n,r)=>{if(Ce.current!=null||ye.current)return;let i=e.touches[0],a=e.currentTarget;if(i==null||a==null)return;Se.current={clientX:i.clientX,clientY:i.clientY},xe.current=a,a.setAttribute(`draggable`,`false`);let o=(e={})=>{let t=e.restoreNativeDraggable??!ye.current;Ce.current!=null&&(clearTimeout(Ce.current),Ce.current=null),document.removeEventListener(`touchmove`,s),document.removeEventListener(`touchend`,c),document.removeEventListener(`touchcancel`,c),ve.current===o&&(ve.current=null),t&&(a.setAttribute(`draggable`,`true`),xe.current===a&&(xe.current=null),Se.current=null)},s=e=>{let t=e.touches[0],n=Se.current;if(t==null||n==null)return;let r=t.clientX-n.clientX,i=t.clientY-n.clientY;r*r+i*i<=100||o()},c=()=>{o()};document.addEventListener(`touchmove`,s,{passive:!0}),document.addEventListener(`touchend`,c),document.addEventListener(`touchcancel`,c),ve.current=o,Ce.current=setTimeout(()=>{if(o({restoreNativeDraggable:!1}),t.startDrag(r)===!1){a.setAttribute(`draggable`,`true`),xe.current===a&&(xe.current=null),Se.current=null;return}ye.current=!0,xe.current=a,a.setAttribute(`draggable`,`false`),a.style.setProperty(`touch-action`,`none`),_e.current=n;let e=a.getBoundingClientRect(),s=us(a);Object.assign(s.style,{height:`${e.height}px`,opacity:`0.85`,transform:`translate3d(${e.left}px, ${e.top}px, 0)`,width:`${e.width}px`}),Yt(s),ge.current=s,be.current={x:i.clientX-e.left,y:i.clientY-e.top};let c=e=>{let t=e.touches[0];if(t==null)return;e.preventDefault();let n=be.current;n!=null&&ge.current!=null&&(ge.current.style.transform=`translate3d(${t.clientX-n.x}px, ${t.clientY-n.y}px, 0)`);let r=Xt(t.clientX,t.clientY);Zt(r),$t(t.clientX,t.clientY)},l=e=>{let n=e.changedTouches[0];n!=null&&Xt(n.clientX,n.clientY),t.completeDrag(),U()},u=()=>{t.cancelDrag(),U()};ve.current=()=>{document.removeEventListener(`touchmove`,c),document.removeEventListener(`touchend`,l),document.removeEventListener(`touchcancel`,u)},document.addEventListener(`touchmove`,c,{passive:!1}),document.addEventListener(`touchend`,l),document.addEventListener(`touchcancel`,u)},is)},rn=e=>{if(M!=null){if(e.key===`Escape`){Rt(),e.preventDefault(),e.stopPropagation();return}xs.has(e.key)&&(e.preventDefault(),e.stopPropagation());return}if(L.isActive()){if(e.isComposing||e.keyCode===229)return;if(e.key===`Escape`)L.cancel();else if(e.key===`Enter`)L.commit();else return;Pe(`focus`),Te(e=>e+1),e.preventDefault(),e.stopPropagation();return}if(u&&e.key===`F2`){Vt(R??void 0),e.preventDefault(),e.stopPropagation();return}if(mt){if(e.key===`Escape`)ue.current=!1,de.current=null,t.closeSearch();else if(e.key===`Enter`){let e=t.getFocusedPath();e!=null&&t.selectOnlyPath(e)}else if(e.key===`ArrowDown`)t.focusNextSearchMatch();else if(e.key===`ArrowUp`)t.focusPreviousSearchMatch();else return;Pe(`focus`),Te(e=>e+1),e.preventDefault(),e.stopPropagation();return}if(m&&_s(e)){t.openSearch(e.key),Te(e=>e+1),e.preventDefault(),e.stopPropagation();return}let n=I&&ys(e),r=bs(e,I),i=r&&w.current!=null?go(w.current):null,a=r?new Set(Os(w.current)):new Set,o=i?.dataset.fileTreeStickyPath??null,c=i?.dataset.fileTreeStickyRow===`true`&&o!=null;if(c&&o!==R&&a.has(o)){let e=D.current;Ke(o,e?.scrollTop??null),t.focusPath(o)}let l=t.getFocusedPath(),d=t.getFocusedIndex(),f=t.getFocusedItem();if(f==null)return;let p=hs(f)?f:null,h=l!=null&&(At.has(l)||c&&o===l&&a.has(l)),g=e.key===`ArrowDown`||e.key===`ArrowUp`||e.key===`ArrowRight`&&p!=null&&p.isExpanded(),_=e.key===`ArrowLeft`&&h&&p!=null&&p.isExpanded(),v=D.current,y=!0;if(e.shiftKey&&e.key===`ArrowDown`)t.extendSelectionFromFocused(1);else if(e.shiftKey&&e.key===`ArrowUp`)t.extendSelectionFromFocused(-1);else if(n&&l!=null&&d>=0){let e=t.getVisibleRows(d,d)[0]??null,n=Ds(l,te.current,k.current);e==null||n==null?y=!1:Bt(e,l)}else if((e.ctrlKey||e.metaKey)&&gs(e))t.toggleFocusedSelection();else if((e.ctrlKey||e.metaKey)&&e.key.toLowerCase()===`a`)t.selectAllVisiblePaths();else switch(e.key){case`ArrowDown`:t.focusNextItem();break;case`ArrowUp`:t.focusPreviousItem();break;case`ArrowRight`:p==null||p.isExpanded()?t.focusNextItem():p.expand();break;case`ArrowLeft`:p!=null&&p.isExpanded()?p.collapse():t.focusParentItem();break;case`Home`:t.focusFirstItem();break;case`End`:t.focusLastItem();break;default:y=!1}if(!y)return;Pe(`focus`);let b=t.getFocusedPath(),x=b!=null&&(At.has(b)||a.has(b)),S=g&&b!==l,C=n&&c&&o===l&&b===l;if((h||C)&&b!=null&&(S&&x||C))Ke(b,v?.scrollTop??null),oe.current=!0,Oe(e=>e===b?e:b);else{let t=e.key===`ArrowUp`&&h&&b!==l;b!=null&&(t||_&&b===l)?(qe(b,As(w.current,v,i,l,s,kt,V)),oe.current=!0,Oe(e=>e===b?e:b)):Ge()}Te(e=>e+1),e.preventDefault(),e.stopPropagation()};Wo(()=>{m&&mt&&(F.current?F.current=!1:ho(O.current))},[mt,m]),Wo(()=>{let e=C.current;switch(wo({hasRenderedInput:e!=null,previousRenamingPath:ce.current,renamingPath:ft})){case`reset`:ce.current=null;return;case`reveal-canonical`:ft!=null&&Ht(ft,{restoreTreeFocus:!1,targetOffset:`live-overlay`});return;case`ignore`:return;case`focus-input`:e!=null&&(Ve.current=null,ce.current=ft,ho(e),e.select());return}},[Et.end,Et.start,ft,Ht,At]),Wo(()=>{let e=w.current;if(e==null)return;let t=null,n=()=>{t!=null&&(clearTimeout(t),t=null)},r=()=>{let t=go(e)?.dataset.itemPath??null;Oe(e=>e===t?e:t)},i=()=>{n(),oe.current=!0,r()},a=i=>{let a=i.relatedTarget;if(a==null){n(),t=setTimeout(()=>{t=null,go(e)==null?(oe.current=!1,Oe(null)):r()},0);return}if(!(a instanceof Node)||!e.contains(a)){n(),oe.current=!1,Oe(null);return}let o=a instanceof HTMLElement?a.dataset.itemPath??null:null;Oe(e=>e===o?e:o)};return e.addEventListener(`focusin`,i),e.addEventListener(`focusout`,a),()=>{n(),e.removeEventListener(`focusin`,i),e.removeEventListener(`focusout`,a)}},[]),Wo(()=>{let e=w.current;e!=null&&(B.physical.scrollTop<=0?e.dataset.scrollAtTop=`true`:delete e.dataset.scrollAtTop)},[B.physical.scrollTop]),Wo(()=>{let e=null,n=D.current,r=S.current,i=w.current;if(n==null)return;ne.current=_o(n,v);let a=()=>{let e=t.getVisibleCount(),r=vo(ne.current,v),i=Math.max(0,e*s-r);n.scrollTop>i&&(n.scrollTop=i),$e(rs({controller:t,itemHeight:s,overscan:l,scrollTop:Math.min(n.scrollTop,i),stickyFolders:_,viewportHeight:r}))};if(!j.current){j.current=!0;let e=t.getFocusedIndex();if(e>=0){let r=vo(ne.current,v),i=t.getVisibleRows(e,e)[0]??null;bo(n,e,s,r,_&&i!=null?Math.max(0,Math.min(i.ancestorPaths.length*s,Math.max(0,r-s))):0)}}A.current=a;let o=t.subscribe(()=>{uo(Ee)&&Te(e=>e+1),a()}),c=()=>{We.current!==!0&&(r!=null&&(r.dataset.isScrolling??=``),i!=null&&(i.dataset.isScrolling??=``),x.current=!0,e!=null&&clearTimeout(e),e=setTimeout(()=>{r!=null&&delete r.dataset.isScrolling,i!=null&&delete i.dataset.isScrolling,x.current=!1,Ie(e=>e+1),e=null},50))},u=null,d=()=>{i!=null&&delete i.dataset.overlayReveal,u!=null&&(clearTimeout(u),u=null)},f=()=>{i!=null&&We.current!==!0&&(n.scrollTop>0||(i.dataset.overlayReveal=`true`,u!=null&&clearTimeout(u),u=setTimeout(()=>{d()},200)))},p=()=>{a(),n.scrollTop>0&&d(),Re.current!=null&&x.current&&Lt.current(),We.current===!0?x.current=!1:(Ae(e=>e==null?e:null),c())},m=()=>{c(),f()},h=new Set([`ArrowUp`,`ArrowDown`,`ArrowLeft`,`ArrowRight`,`PageUp`,`PageDown`,`Home`,`End`,` `,`Spacebar`]),g=e=>{h.has(e.key)&&m()};n.addEventListener(`scroll`,p,{passive:!0}),n.addEventListener(`wheel`,m,{passive:!0}),n.addEventListener(`touchmove`,m,{passive:!0}),n.addEventListener(`keydown`,g);let y=typeof ResizeObserver<`u`?new ResizeObserver(e=>{let t=e[0]==null?null:yo(e[0]);ne.current=t??_o(n,v),a()}):null;return y?.observe(n),()=>{A.current=()=>{},o(),n.removeEventListener(`scroll`,p),n.removeEventListener(`wheel`,m),n.removeEventListener(`touchmove`,m),n.removeEventListener(`keydown`,g),e!=null&&clearTimeout(e),u!=null&&clearTimeout(u),r!=null&&delete r.dataset.isScrolling,i!=null&&(delete i.dataset.isScrolling,delete i.dataset.overlayReveal),x.current=!1,ne.current=null,y?.disconnect()}},[t,v,s,l,_]),Wo(()=>{I||M==null||Rt(!1)},[Rt,I,M]);let an=Go(()=>M==null?null:`${M.path}::${M.source}`,[M]);Wo(()=>{if(an==null){g?.clearSlotContent(T);return}let t=Re.current;if(t==null)return;let n=b.current??y.current;if(n==null)return;let r={anchorElement:n,anchorRect:t.anchorRect??Cs(n.getBoundingClientRect()),close:e=>{Lt.current(e?.restoreFocus??!0,t.token)},restoreFocus:()=>{It.current&&Ft.current(Re.current?.path??null)}},i=e?.contextMenu?.render?.(t.item,r)??null;return g?.setSlotContent(T,i),e?.contextMenu?.onOpen?.(t.item,r),Is(i),queueMicrotask(()=>{i!=null&&i.isConnected&&document.activeElement===i&&Is(i)}),()=>{g?.clearSlotContent(T)}},[an,e?.contextMenu,g]),Wo(()=>{M!=null&&t.getItem(M.path)==null&&Rt()},[Rt,M,t]),Wo(()=>{if(M==null)return;let e=w.current?.getRootNode(),t=e instanceof ShadowRoot?e.host:w.current,n=e=>{let n=e.target;n instanceof Node&&(Ss(e)||y.current?.contains(n)!==!0&&t?.contains(n)!==!0&&Rt())},r=e=>{e.key===`Escape`&&(e.preventDefault(),e.stopPropagation(),Rt())};return document.addEventListener(`mousedown`,n,!0),document.addEventListener(`keydown`,r,!0),()=>{document.removeEventListener(`mousedown`,n,!0),document.removeEventListener(`keydown`,r,!0)}},[Rt,M]),Wo(()=>{let e=D.current,n=w.current;if(e==null||n==null){se.current=R;return}let r=R==null?null:k.current.get(R)??null,i=go(n),a=i?.dataset.itemPath??null,o=pt&&C.current===i,c=m&&O.current===i,l=ue.current&&!mt,u=de.current??0,d=Ve.current,f=N.current,p=He.current,h=P.current,g=i!=null,v=oe.current||g,y=se.current!==R,b=f!=null&&f===R&&R!=null,x=!1,S=!1;if(gt!=null&&gt.id!==re.current){re.current=gt.id;let n=gt.visibleIndex,r=t.getVisibleRows(n,n)[0]??null;if(r!=null){let t=_?Math.max(0,Math.min(r.ancestorPaths.length*s,Math.max(0,V-s))):kt;x=!0,S=xo(e,n,s,V,H,gt.offset,t)}t.clearScrollRequest(gt.id)}let ee=!x&&l&&So(e,z,s,V,H,u),T=!x&&d!=null&&d===R&&So(e,z,s,V,H,kt),E=!x&&p!=null&&p.path===R&&So(e,z,s,V,H,p.viewportOffset),te=!x&&h!=null&&h.path===R&&e.scrollTop!==h.scrollTop;te&&(e.scrollTop=h.scrollTop),(te||S||T||E||ee||v&&y&&d!==R&&!b&&bo(e,z,s,V,kt))&&A.current(),x?se.current=R:v?o||c&&!l?se.current=R:r==null?(l&&z>=0&&(So(e,z,s,V,H,u),A.current()),se.current=R):((y||l||d===R||f===R||p?.path===R||h?.path===R||a==null||a!==R)&&(ho(r),d===R&&(Ve.current=null),f===R&&(N.current=null),p?.path===R&&(He.current=null),h?.path===R&&(P.current=null),ue.current=!1,de.current=null),se.current=R):se.current=R},[t,z,R,jt,s,pt,mt,Et,V,m,gt,_,kt,H,Tt]);let on=z>=0&&z>=B.visible.startIndex&&z<=B.visible.endIndex,sn=R!=null&&Dt.some(e=>es(e.row)===R),cn=on||sn,ln=rt&&oe.current===!0&&cn?R:null,un=Ne===`pointer`?ke:null,dn=M?.path??Ue.current??un??ln??ke,fn=M?.source===`right-click`;Wo(()=>{x.current&&M==null||zt(lt(dn))},[M,lt,Et,V,Fe,Dt,dn,zt,Tt]);let pn=$(e=>{if(x.current||Ss(e))return;let t=e.target;if(!(t instanceof HTMLElement)||t.closest?.(`[data-type="context-menu-trigger"]`)!=null)return;let n=t.closest?.(`[data-file-tree-sticky-row="true"]`),r=t.closest?.(`[data-type="item"]`),i=n instanceof HTMLElement?n.dataset.fileTreeStickyPath??null:r instanceof HTMLElement?r.dataset.itemPath??null:null;i!=null&&Pe(e=>e===`pointer`?e:`pointer`),Ae(e=>e===i?e:i)},[]),mn=$(()=>{Ae(null)},[]);Wo(()=>{if(!_t)return;let e=()=>{U(),t.cancelDrag()};return window.addEventListener(`dragend`,e),()=>{window.removeEventListener(`dragend`,e),U(),t.cancelDrag()}},[t,_t]);let hn=e=>{if(!_t||t.getDragSession()==null||ye.current)return;let n=ls(e.target instanceof HTMLElement?e.target:null);t.setDragTarget(n);let r=t.getDragSession()?.target??null;Zt(r),$t(e.clientX,e.clientY),e.dataTransfer!=null&&(e.dataTransfer.dropEffect=`move`),e.preventDefault()},gn=e=>{if(!_t||t.getDragSession()==null||ye.current)return;let n=e.relatedTarget;n instanceof Node&&w.current?.contains(n)===!0||(Kt(),Jt(),t.setDragTarget(null))},W=e=>{_t&&t.getDragSession()!=null&&!ye.current&&(e.preventDefault(),Xt(e.clientX,e.clientY),t.completeDrag(),qt(),Kt(),Jt(),_e.current=null)},_n=B.window.height,vn=B.window.offsetTop,yn=Math.min(0,V-_n),bn=Math.min(0,V-_n-kt),xn=De===R||ue.current,G=R!=null&&xn&&!jt&&z>=0?Tt[z]??t.getVisibleRows(z,z)[0]??null:null,K=G==null?null:Co(z,s,Et,_n),Sn=_e.current,Cn=xt!=null&&Sn!=null&&Sn.path===xt&&Sn.index>=Et.start&&Sn.index<=Et.end,wn=xt!=null&&Sn!=null&&Sn.path===xt&&!Cn&&Sn.path!==G?.path?Sn:null,Tn=wn==null?null:Co(wn.index,s,Et,_n),En=vs((z>=0?Tt[z]??t.getVisibleRows(z,z)[0]??null:null)?.ancestorPaths.at(-1)??null),Dn=mt&&R!=null?Ns(o,R,!jt):void 0,On=M?.path??(mt?R:De),kn=M?.path??ke,An=lt(dn),jn=I&&rt&&!fn&&!pt&&An!=null&&je!=null&&dn!=null,Mn=I&&(jn||M!=null),Nn=M?.anchorRect,Pn=Nn==null&&An!=null&&je!=null&&(M!=null||jn)?je:null,Fn=Nn==null?Pn==null?void 0:{top:`${Pn}px`}:{left:`${Nn.left}px`,position:`fixed`,right:`auto`,top:`${Nn.top}px`},In=fn?{opacity:`0`}:void 0,Ln=$((e,n,r,i)=>{let a=Do({event:{ctrlKey:e.ctrlKey,metaKey:e.metaKey,shiftKey:e.shiftKey},isDirectory:n.kind===`directory`,isSearchOpen:mt,mode:i}),o=a.toggleDirectory&&n.kind===`directory`,s=o?t.resolveMountedDirectoryPathFromInput(r):null;if(o&&s==null)return;let c=s??r;switch(a.selection.kind){case`range`:t.selectPathRange(c,a.selection.additive);break;case`toggle`:t.togglePathSelectionFromInput(c);break;case`single`:t.selectOnlyMountedPathFromInput(c)}let l=e.currentTarget instanceof HTMLElement?e.currentTarget:null,u=n.index>=B.visible.startIndex&&n.index<=B.visible.endIndex,d=i===`flow`&&u&&l!=null&&l.dataset.itemParked!==`true`;t.focusMountedPathFromInput(c),d&&(oe.current=!0,Oe(e=>e===c?e:c),Pe(`focus`)),o&&t.toggleMountedDirectoryFromInput(c),a.closeSearch&&t.closeSearch(),a.revealCanonical&&Ht(c,{targetOffset:`sticky-parents`})},[t,mt,B.visible.endIndex,B.visible.startIndex,Ht]),Rn=()=>{if(x.current||!rt||dn==null||An==null)return;let e=t.getItem(dn);if(e==null)return;zt(An),It.current=!0;let n=e.getPath();Le({anchorRect:null,item:{kind:e.isDirectory()?`directory`:`file`,name:An.getAttribute(`aria-label`)??dn,path:n},path:n,source:`button`,token:Be(n,`button`)})},zn={contextHoverPath:kn,contextMenuButtonTriggerEnabled:rt,contextMenuButtonVisibility:it,contextMenuEnabled:I,contextMenuRightClickEnabled:at,contextMenuTriggerMode:nt,controller:t,directoriesWithGitChanges:i,dragAndDropEnabled:_t,draggedPathSet:yt,dragTarget:bt,gitLaneActive:ut,gitStatusByPath:n,handleRowDragEnd:tn,handleRowDragStart:en,handleRowTouchStart:nn,ignoredGitDirectories:r,ignoredInheritanceCache:we,instanceId:o,itemHeight:s,labels:c,onKeyDown:rn,onRowClick:Ln,openContextMenuForRow:Bt,registerButton:ot,registerRenameInput:ct,renameView:L,renderDecorationForRow:Mt,resolveIcon:dt,shouldSuppressContextMenu:Ut,visualFocusPath:On},Bn={...zn,registerButton:st};return Y(`div`,{ref:w,id:St,"data-file-tree-context-menu-button-visibility":I&&rt?it:void 0,"data-file-tree-context-menu-trigger-mode":I?nt:void 0,"data-file-tree-has-context-menu-action-lane":I&&rt?`true`:void 0,"data-file-tree-has-git-lane":ut?`true`:void 0,"data-file-tree-virtualized-root":`true`,onDragLeave:_t?gn:void 0,onDragOver:_t?hn:void 0,onDrop:_t?W:void 0,onKeyDown:rn,onPointerLeave:I?mn:void 0,onPointerOver:I?pn:void 0,role:`tree`,tabIndex:-1,style:{outline:`none`,position:`relative`},children:[Y(`style`,{"data-file-tree-guide-style":`true`,dangerouslySetInnerHTML:{__html:En}}),Y(`slot`,{name:ee,"data-type":`header-slot`}),m?Y(`div`,{"data-file-tree-search-container":!0,"data-open":mt?`true`:`false`,children:Y(`input`,{ref:O,"aria-activedescendant":Dn,"aria-controls":St,placeholder:c.searchPlaceholder,"data-file-tree-search-input":!0,"data-file-tree-search-input-fake-focus":Je?`true`:void 0,value:ht,onBlur:()=>{(p!==`retain`||Xe.current)&&t.closeSearch()},onFocus:Ze,onPointerDown:Ze,onInput:e=>{Ze();let n=e.currentTarget;t.setSearch(n.value)}})}):null,Y(`div`,{ref:D,"data-file-tree-virtualized-scroll":`true`,children:[_&&et&&Dt.length>0?Y(`div`,{"aria-hidden":`true`,"data-file-tree-sticky-overlay":`true`,children:Y(`div`,{"data-file-tree-sticky-overlay-content":`true`,style:{height:`${Ct}px`},children:Dt.map((e,t)=>Rs(Bn,e.row,`sticky:${es(e.row)}`,{mode:`sticky`,style:{left:`0`,position:`absolute`,right:`0`,top:`${e.top}px`,zIndex:`${Dt.length-t}`}}))})}):null,Y(`div`,{ref:S,"data-file-tree-virtualized-list":`true`,style:{height:`${H}px`},children:[Y(`div`,{"data-file-tree-virtualized-sticky-offset":`true`,"aria-hidden":`true`,style:{height:`${vn}px`}}),Y(`div`,{"data-file-tree-virtualized-sticky":`true`,style:{height:`${_n}px`,top:`${yn}px`,bottom:`${bn}px`},children:[zs(zn,Et,At),G!=null&&K!=null?Rs(zn,G,`parked:${G.path}`,{isParked:!0,style:{left:`0`,opacity:`0`,pointerEvents:xt===G.path?`none`:void 0,position:`absolute`,right:`0`,top:`${K}px`}}):null,wn!=null&&Tn!=null?Rs(zn,wn,`parked-drag:${wn.path}`,{isParked:!0,style:{left:`0`,opacity:`0`,pointerEvents:`none`,position:`absolute`,right:`0`,top:`${Tn}px`}}):null]})]})]}),I?Y(`div`,{ref:y,"data-type":`context-menu-anchor`,"data-visible":Mn?`true`:`false`,style:Fn,children:[Y(`button`,{ref:b,type:`button`,"data-type":E,"aria-label":c.contextMenuTrigger,"aria-haspopup":`menu`,"aria-expanded":M==null?`false`:`true`,"data-visible":jn?`true`:`false`,onMouseDown:e=>{e.preventDefault()},onClick:e=>{e.preventDefault(),e.stopPropagation(),M==null?Rn():Rt()},tabIndex:-1,style:In,children:Y(Ma,{...dt(`file-tree-icon-ellipsis`)})}),M==null?null:Y(`slot`,{name:T})]}):null,M==null?null:Y(`div`,{"data-type":`context-menu-wash`,"aria-hidden":`true`,onMouseDownCapture:e=>{e.preventDefault(),Rt()},onTouchStartCapture:e=>{e.preventDefault(),e.stopPropagation(),Rt()},onTouchMoveCapture:e=>{e.preventDefault(),e.stopPropagation()},onWheelCapture:e=>{e.preventDefault(),e.stopPropagation()}})]})}var Vs={hydrateRoot:(e,t)=>{Da(ra(Bs,t),e)},renderRoot:(e,t)=>{Ea(ra(Bs,t),e)},unmountRoot:e=>{Ea(null,e)}};function Hs(e,t){Vs.renderRoot(e,t)}function Us(e,t){Vs.hydrateRoot(e,t)}function Ws(e){Vs.unmountRoot(e)}var Gs=class{#e=new Map;#t=null;clearAll(){for(let e of this.#e.values())e.remove();this.#e.clear()}clearSlotContent(e){let t=this.#n(e);t!=null&&(t.remove(),this.#e.delete(e))}setHost(e){if(this.#t=e,e!=null){this.#i(e);for(let[e,t]of this.#e)this.#r(e,t)}}setSlotContent(e,t){let n=this.#n(e);n===t?t!=null&&(this.#e.set(e,t),this.#r(e,t)):(n?.remove(),t==null?this.#e.delete(e):(this.#e.set(e,t),this.#r(e,t)))}setSlotHtml(e,t){let n=t?.trim()??``;if(n.length===0){this.setSlotContent(e,null);return}let r=this.#n(e);if(r!=null&&r.innerHTML===n){this.#e.set(e,r),this.#r(e,r);return}let i=document.createElement(`div`);i.innerHTML=n,this.setSlotContent(e,i)}#n(e){let t=this.#e.get(e)??null;if(t!=null)return t;let n=this.#t;if(n==null)return null;for(let t of Array.from(n.children))if(t instanceof HTMLElement&&t.dataset.fileTreeManagedSlot===e)return t;return null}#r(e,t){t.slot=e,t.dataset.fileTreeManagedSlot=e,this.#t!=null&&t.parentNode!==this.#t&&this.#t.appendChild(t)}#i(e){for(let t of Array.from(e.children)){if(!(t instanceof HTMLElement))continue;let e=t.dataset.fileTreeManagedSlot;e==null||this.#e.has(e)||this.#e.set(e,t)}}};Array.isArray;var Ks=0;function qs(e){return e!=null&&e.length>0?e:(Ks+=1,`pst_ft_${Ks}`)}function Js({initialVisibleRowCount:e,itemHeight:t}){return e==null?420:Math.max(0,e)*(t??le)}function Ys(e){if(typeof document>`u`)return;let t=document.createElement(`div`);t.innerHTML=e;let n=t.querySelector(`svg`);return n instanceof SVGElement?n:void 0}function Xs(e){return e.querySelector(`#file-tree-icon-chevron`)instanceof SVGElement&&e.querySelector(`#file-tree-icon-file`)instanceof SVGElement&&e.querySelector(`#file-tree-icon-dot`)instanceof SVGElement&&e.querySelector(`#file-tree-icon-lock`)instanceof SVGElement}function Zs(e){return Array.from(e.children).filter(e=>e instanceof SVGElement)}var Qs=class{static LoadedCustomComponent=!0;#e;#t;#n;#r;#i;#a;#o;#s;#c;#l=new Gs;#u;#d;#f;#p;#m;#h;#g;#_;#v;#y;#b=null;#x;#S=!1;#C=!1;constructor(e){let{composition:t,density:n,fileTreeSearchMode:r,gitStatus:i,id:a,initialSearchQuery:o,icons:s,itemHeight:c,labels:l,onSearchChange:u,onSelectionChange:d,overscan:f,renderRowDecoration:p,renaming:m,search:h,searchBlurBehavior:g,searchFakeFocus:_,stickyFolders:v,unsafeCSS:y,initialVisibleRowCount:b,...x}=e;this.#e=t,this.#n=qs(a),this.#p=Ni(i),this.#m=s,this.#h=oe(l),this.#g=y,this.#r=d,this.#i=p,this.#a=m!=null&&m!==!1,this.#o=g,this.#s=h===!0,this.#c=_===!0,this.#u=ce(n,c),this.#d={itemHeight:this.#u.itemHeight,overscan:f,stickyFolders:v,initialVisibleRowCount:b},this.#t=new Oi({...x,fileTreeSearchMode:r,initialSearchQuery:o,onSearchChange:u,renaming:m}),this.#y=this.#t.getSelectionVersion(),this.#b=this.#r==null?null:this.subscribe(()=>{this.#O()})}unmount(){this.#x!=null&&(Ws(this.#x),delete this.#x.dataset.fileTreeVirtualizedWrapper,this.#x=void 0),this.#l.clearAll(),this.#l.setHost(null),this.#f!=null&&(delete this.#f.dataset.fileTreeVirtualized,this.#L(this.#f),this.#f=void 0)}cleanUp(){this.unmount(),this.#b?.(),this.#b=null,this.#t.destroy()}getFileTreeContainer(){return this.#f}getItem(e){return this.#t.getItem(e)}getFocusedItem(){return this.#t.getFocusedItem()}getFocusedPath(){return this.#t.getFocusedPath()}getFocusedIndex(){return this.#t.getFocusedIndex()}getVisibleCount(){return this.#t.getVisibleCount()}getVisibleRows(e,t){return this.#t.getVisibleRows(e,t)}getSelectedPaths(){return this.#t.getSelectedPaths()}getComposition(){return this.#e}getItemHeight(){return this.#u.itemHeight}getDensityFactor(){return this.#u.factor}subscribe(e){let t=!1;return this.#t.subscribe(()=>{t?e():t=!0})}focusPath(e){this.#t.focusPath(e)}focusFirstItem(){this.#t.focusFirstItem()}focusLastItem(){this.#t.focusLastItem()}focusNextItem(){this.#t.focusNextItem()}focusPreviousItem(){this.#t.focusPreviousItem()}focusParentItem(){this.#t.focusParentItem()}scrollToPath(e,t){this.#t.scrollToPath(e,t)}focusNearestPath(e){return this.#t.focusNearestPath(e)}add(e){this.#t.add(e)}batch(e){this.#t.batch(e)}applyGitStatusPatch(e){let t=Pi(this.#p,e);if(t===this.#p)return;this.#p=t;let n=this.#E();n!=null&&Hs(n.wrapper,this.#T())}move(e,t,n){this.#t.move(e,t,n)}onMutation(e,t){return this.#t.onMutation(e,t)}setSearch(e){this.#t.setSearch(e)}openSearch(e){this.#t.openSearch(e)}closeSearch(){this.#t.closeSearch()}isSearchOpen(){return this.#t.isSearchOpen()}getSearchValue(){return this.#t.getSearchValue()}getSearchMatchingPaths(){return this.#t.getSearchMatchingPaths()}focusNextSearchMatch(){this.#t.focusNextSearchMatch()}focusPreviousSearchMatch(){this.#t.focusPreviousSearchMatch()}startRenaming(e,t){return this.#t.startRenaming(e,t)}remove(e,t){this.#t.remove(e,t)}resetPaths(e,t){Array.isArray(e)?this.#t.resetPaths(e,t):this.#t.resetPaths(e)}setComposition(e){this.#e=e;let t=this.#E();t!=null&&(this.#k(),Hs(t.wrapper,this.#T()))}setGitStatus(e){let t=Ni(e,this.#p);if(t===this.#p)return;this.#p=t;let n=this.#E();n!=null&&Hs(n.wrapper,this.#T())}setIcons(e){this.#m=e;let t=this.#E();t!=null&&(this.#D(t.host,t.wrapper),Hs(t.wrapper,this.#T()))}setLabels(e){this.#h=oe(e);let t=this.#E();t!=null&&Hs(t.wrapper,this.#T())}hydrate({fileTreeContainer:e}){let t=this.#F(e),n=this.#P(t);this.#k(),Us(n,this.#T())}render({containerWrapper:e,fileTreeContainer:t}){let n=this.#F(t??this.#f,e),r=this.#P(n);this.#k(),Hs(r,this.#T())}#w(){return{initialViewportHeight:Js({initialVisibleRowCount:this.#d.initialVisibleRowCount,itemHeight:this.#d.itemHeight}),itemHeight:this.#d.itemHeight,overscan:this.#d.overscan,stickyFolders:this.#d.stickyFolders}}#T(){return{composition:this.#e,controller:this.#t,gitStatusByPath:this.#p?.statusByPath,ignoredGitDirectories:this.#p?.ignoredDirectoryPaths,directoriesWithGitChanges:this.#p?.directoriesWithChanges,icons:this.#m,instanceId:this.#n,labels:this.#h,renamingEnabled:this.#a,renderRowDecoration:this.#i,searchBlurBehavior:this.#o,searchEnabled:this.#s,searchFakeFocus:this.#c,slotHost:this.#l,...this.#w()}}#E(){let e=this.#f,t=this.#x;return e==null||t==null?null:{host:e,wrapper:t}}#D(e,t){let n=e.shadowRoot;n!=null&&(this.#A(n),this.#j(n)),this.#M(t)}#O(){let e=this.#r;if(e==null)return;let t=this.#t.getSelectionVersion();t!==this.#y&&(this.#y=t,e(this.#t.getSelectedPaths()))}#k(){let e=this.#e?.header?.render;e==null?this.#l.setSlotHtml(ee,this.#e?.header?.html??null):this.#l.setSlotContent(ee,e())}#A(e){let t=Zs(e).find(e=>Xs(e)),n=Ys(f(m(this.#m).set));n!=null&&(t==null||t.outerHTML!==n.outerHTML)&&(t==null?e.prepend(n):t.replaceWith(n))}#j(e){let t=Zs(e),n=t.find(e=>Xs(e)),r=t.filter(e=>e!==n),i=m(this.#m).spriteSheet?.trim()??``;if(i.length===0){for(let e of r)e.remove();return}let a=Ys(i);if(a==null)for(let e of r)e.remove();else if(r.length!==1||r[0].outerHTML!==a.outerHTML){for(let e of r)e.remove();e.appendChild(a)}}#M(e){let t=m(this.#m);t.colored&&p(t.set)?e.dataset.fileTreeColoredIcons=`true`:delete e.dataset.fileTreeColoredIcons}#N(e){let t=e.querySelector(`style[${x}]`);this.#_==null&&t instanceof HTMLStyleElement&&(this.#_=t),this.#g==null||this.#g===``?(this.#_?.remove(),this.#_=void 0,this.#v=void 0):(this.#_?.parentNode!==e||this.#v!==this.#g)&&(this.#_??=document.createElement(`style`),this.#_.setAttribute(x,``),this.#_.parentNode!==e&&e.appendChild(this.#_),this.#_.textContent=pe(this.#g),this.#v=this.#g)}#P(e){if(this.#x!=null)return this.#x;let t=e.shadowRoot;if(t==null)throw Error(`FileTree requires a shadow root`);let n=Array.from(t.children).filter(e=>e instanceof HTMLDivElement&&typeof e.dataset.fileTreeId==`string`&&e.dataset.fileTreeId.length>0),r=n.find(e=>e.dataset.fileTreeId===this.#n)??n[0];return r!=null&&(this.#n=r.dataset.fileTreeId??this.#n),this.#x=r??document.createElement(`div`),this.#x.dataset.fileTreeId=this.#n,this.#x.dataset.fileTreeVirtualizedWrapper=`true`,this.#D(e,this.#x),this.#x.parentNode!==t&&t.appendChild(this.#x),this.#x}#F(e,t){let n=e??this.#f??document.createElement(`file-tree-container`);t!=null&&n.parentNode!==t&&t.appendChild(n);let r=n.shadowRoot??n.attachShadow({mode:`open`});return ye(n,r),this.#N(r),n.dataset.fileTreeVirtualized=`true`,n.style.display=`flex`,this.#I(n),this.#l.setHost(n),this.#f=n,n}#I(e){e.style.getPropertyValue(`--trees-item-height`)===``&&(e.style.setProperty(`--trees-item-height`,`${String(this.#u.itemHeight)}px`),this.#S=!0),e.style.getPropertyValue(`--trees-density-override`)===``&&(e.style.setProperty(`--trees-density-override`,String(this.#u.factor)),this.#C=!0)}#L(e){this.#S&&=(e.style.removeProperty(`--trees-item-height`),!1),this.#C&&=(e.style.removeProperty(`--trees-density-override`),!1)}};function $s(e){let[t]=(0,D.useState)(()=>new Qs(e)),n=(0,D.useRef)({timeout:null,model:t});return(0,D.useEffect)(()=>{let{current:e}=n;return e.timeout!=null&&(clearTimeout(e.timeout),e.timeout=null),()=>{e.timeout=setTimeout(()=>e.model.cleanUp(),1)}},[]),{model:t}}var ec=`
  :host {
    --trees-bg-override: transparent;
    --trees-selected-bg-override: color-mix(in srgb, currentColor 12%, transparent);
    --trees-hover-bg-override: color-mix(in srgb, currentColor 7%, transparent);
    --trees-border-color-override: color-mix(in srgb, currentColor 14%, transparent);
    --trees-font-family-override: var(--font-sans);
    --trees-font-size-override: 0.75rem;
  }
  [data-truncate-content='visible'] { overflow: hidden; text-overflow: ellipsis; }
  [data-truncate-marker] { display: none; }
  button[data-type='item'], button[data-type='item']::before { border-radius: var(--radius-md); }
  svg[data-icon-name='t3-tree-icon-loading'] { opacity: 0.6; }
  @media (forced-colors: active) {
    :host {
      --trees-selected-bg-override: Highlight;
      --trees-selected-fg-override: HighlightText;
      --trees-selected-focused-border-color-override: HighlightText;
    }
    button[data-item-selected='true'] { forced-color-adjust: none; }
    button[data-item-selected='true'] * { color: HighlightText; }
  }
  @media (prefers-reduced-motion: no-preference) {
    svg[data-icon-name='t3-tree-icon-loading'] { animation: t3-tree-spin 1s linear infinite; }
  }
  @keyframes t3-tree-spin { to { transform: rotate(360deg); } }
`;function tc(e){return{colorScheme:e,"--trees-fg-override":`var(--contrast-foreground)`,"--trees-fg-muted-override":`var(--contrast-muted-foreground)`,"--trees-status-ignored-override":`var(--contrast-muted-foreground)`}}function nc(e){let t=e.nativeEvent.composedPath().find(e=>e instanceof HTMLElement&&e.matches(`button[data-type='item']`));if(!t)return;let n=t.getAttribute(`aria-label`),r=Array.from(t.querySelectorAll(`[data-truncate-content='visible']`)).some(e=>e.scrollWidth>e.clientWidth);n&&r?t.title=n:t.removeAttribute(`title`)}function rc(e){return typeof e!=`object`||!e||!(`isDirectory`in e)||typeof e.isDirectory!=`function`||!e.isDirectory()||!(`isExpanded`in e)||typeof e.isExpanded!=`function`||!(`expand`in e)||typeof e.expand!=`function`||!(`collapse`in e)||typeof e.collapse!=`function`?null:e}function ic(e,t){let n=!1,r=!0,i=e.subscribe(()=>{n||(n=!0,queueMicrotask(()=>{n=!1,r&&t()}))});return()=>{r=!1,i()}}function ac(e,t){return t.length>0&&t.every(t=>{let n=rc(e.getItem(t));return n!==null&&n.isExpanded()})}function oc(e,t,n){for(let r of t){let t=rc(e.getItem(r));t!==null&&t.isExpanded()!==n&&(n?t.expand():t.collapse())}}function sc(e){let t=new Map;for(let n of e){let e=n.path.slice(0,Math.max(0,n.path.lastIndexOf(`/`)));t.set(e,t.has(e)?null:n)}return t}function cc(e){let t=!1,n=!1;return()=>{if(t)n=!0;else{t=!0;try{do n=!1,e();while(n)}finally{t=!1}}}}var lc=`t3code.fileTreeExpandedDirectories`,uc=20,dc=100,fc=o(n({root:c,paths:o(c)}));function pc(){try{return i(lc,fc)??[]}catch(e){return console.error(e),[]}}function mc(e){return e.length<=dc?e:e.map(e=>({path:e,depth:e.split(`/`).length})).sort((e,t)=>e.depth-t.depth).slice(0,dc).map(({path:e})=>e)}function hc(e){return mc(pc().find(t=>t.root===e)?.paths??[])}function gc(e,t){let n=pc().filter(t=>t.root!==e),r=t.length>0?[{root:e,paths:mc(t)},...n]:n;try{a(lc,r.slice(0,uc),fc)}catch(e){console.error(e)}}var _c=t(),vc=160,yc=560,bc=256;function xc(e){let t=(0,_c.c)(33),{resizable:n,children:i,storageKey:a,defaultWidth:o,defaultWidthFraction:s,minWidth:c,resizeLabel:u}=e,d=a===void 0?`t3code.fileExplorerWidth`:a,f=o===void 0?256:o,p=c===void 0?vc:c,m=r(),[y,b]=(0,D.useState)(yc),[x,S]=(0,D.useState)(f),C;t[0]!==y||t[1]!==p||t[2]!==x||t[3]!==d?(C={storageKey:d,defaultWidth:x,minWidth:p,maxWidth:y,edge:`left`},t[0]=y,t[1]=p,t[2]=x,t[3]=d,t[4]=C):C=t[4];let{width:w,setWidth:ee,handlers:T}=g(C),E;t[5]!==f||t[6]!==s||t[7]!==p||t[8]!==n?(E=e=>{let t=e?.parentElement;if(!t||!n)return;let r=()=>{let e=Math.max(p,Math.min(f,t.clientWidth*(s??1))),n=Math.max(t.clientWidth-bc,s===void 0?p:e);b(Math.max(p,Math.min(yc,n))),S(e)};return r(),h(t,r)},t[5]=f,t[6]=s,t[7]=p,t[8]=n,t[9]=E):E=t[9];let k;t[10]===m?k=t[11]:(k=m({$_hash:`4f35510f82831e79`,$_tree:`File explorer`}),t[10]=m,t[11]=k);let te=n?`border-l border-border/60`:`flex-1`,A;t[12]===te?A=t[13]:(A=l(`relative flex min-h-0 min-w-0 shrink-0 bg-background`,te),t[12]=te,t[13]=A);let ne;t[14]!==n||t[15]!==w?(ne=n?{[v]:`${w}px`,width:`var(${v})`}:void 0,t[14]=n,t[15]=w,t[16]=ne):ne=t[16];let re;t[17]!==m||t[18]!==T||t[19]!==y||t[20]!==p||t[21]!==n||t[22]!==u||t[23]!==ee||t[24]!==w?(re=n?(0,O.jsx)(_,{handlers:T,label:u??m({$_hash:`6e121d73fc197357`,$_tree:`Resize file explorer`}),tabIndex:0,"aria-valuenow":w,"aria-valuemin":p,"aria-valuemax":y,onKeyDown:e=>{if(e.altKey||e.ctrlKey||e.metaKey)return;let t;switch(e.key){case`ArrowLeft`:t=w+16;break;case`ArrowRight`:t=w-16;break;case`Home`:t=p;break;case`End`:t=y;break;default:return}e.preventDefault(),e.stopPropagation(),ee(t)}}):null,t[17]=m,t[18]=T,t[19]=y,t[20]=p,t[21]=n,t[22]=u,t[23]=ee,t[24]=w,t[25]=re):re=t[25];let j;return t[26]!==i||t[27]!==re||t[28]!==E||t[29]!==k||t[30]!==A||t[31]!==ne?(j=(0,O.jsxs)(`aside`,{ref:E,"aria-label":k,className:A,style:ne,children:[re,i]}),t[26]=i,t[27]=re,t[28]=E,t[29]=k,t[30]=A,t[31]=ne,t[32]=j):j=t[32],j}export{hc as a,gc as c,nc as d,$s as f,sc as i,ec as l,ac as n,oc as o,ie as p,cc as r,ic as s,xc as t,tc as u};
