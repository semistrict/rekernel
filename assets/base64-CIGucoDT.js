const e=Uint8Array;function t(t){if(e.fromBase64)return e.fromBase64(t);let n=atob(t),r=new Uint8Array(n.length);for(let e=0;e<n.length;e++)r[e]=n.charCodeAt(e);return r}export{t};
