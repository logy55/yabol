import{build}from'esbuild';
await build({entryPoints:['src/saju/calendar-entry.js'],bundle:true,format:'esm',target:'es2022',minify:true,legalComments:'inline',banner:{js:'/*! lunar-javascript 1.7.8 — Copyright (c) 2018 6tail. MIT License: saju-calendar-LICENSE.txt */'},outfile:'dist/saju-calendar.js'});
