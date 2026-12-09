import { describe, expect, it } from 'vitest';
import { createRequire } from 'module';

const require = createRequire(import.meta.url);
const {
  scanSource,
} = require('../../../../../../script/design/check-ui-standards');

describe('check-ui-standards.js hex color and syntax detection (L-04)', () => {
  it('allows single-line and multiline Vue slot shorthands like #add and #abc', () => {
    const singleLine = `<template #add>
  <div>ok</div>
</template>`;
    expect(scanSource('Test.vue', singleLine)).toEqual([]);

    const multiline = [
      '<template',
      '  v-if="visible"',
      '  #add="{ item }"',
      '>',
      '  <span>{{ item }}</span>',
      '</template>',
    ].join('\n');
    expect(scanSource('Test.vue', multiline)).toEqual([]);

    const componentSlot = [
      '<CustomDrawer',
      '  #abc="slotProps"',
      '>',
      '  <div />',
      '</CustomDrawer>',
    ].join('\n');
    expect(scanSource('Test.vue', componentSlot)).toEqual([]);
  });

  it('allows CSS ID selectors like #abc, #abc.foo, #abc:hover, :not(#abc), and media-nested #abc', () => {
    const cssSelectors = [
      '<style scoped>',
      '#abc {',
      '  display: block;',
      '}',
      '#abc.foo:hover {',
      '  opacity: 0.9;',
      '}',
      '.wrapper > #abc, #def {',
      '  margin: 0;',
      '}',
      'div:not(#abc) {',
      '  padding: 0;',
      '}',
      '@media (min-width: 768px) {',
      '  #abc {',
      '    display: flex;',
      '  }',
      '}',
      '</style>',
    ].join('\n');
    expect(scanSource('Test.vue', cssSelectors)).toEqual([]);

    // Standalone CSS snippet without <style> wrapper
    expect(scanSource('Test.css', '#abc { display: block; }')).toEqual([]);
  });

  it('still flags all four hex color lengths (3, 4, 6, 8) with exact line numbers', () => {
    const source = [
      '<template',
      '  #add',
      '>',
      '  <div class="bg-[#abc]" />',
      '  <div class="text-[#abcd]" />',
      '  <div style="color: #aabbcc" />',
      '  <div class="border-[#aabbccdd]" />',
      '</template>',
      '<script setup>',
      "const tone = '#123456';",
      '</script>',
      '<style scoped>',
      '#abc {',
      '  color: #def;',
      '  background: #1234;',
      '  border-color: #112233;',
      '  box-shadow: 0 0 0 1px #11223344;',
      '}',
      '</style>',
    ].join('\n');

    const violations = scanSource('Sample.vue', source);
    expect(violations).toEqual([
      'Sample.vue:4 — forbidden hardcoded hex color literal: "#abc"',
      'Sample.vue:5 — forbidden hardcoded hex color literal: "#abcd"',
      'Sample.vue:6 — forbidden hardcoded hex color literal: "#aabbcc"',
      'Sample.vue:7 — forbidden hardcoded hex color literal: "#aabbccdd"',
      'Sample.vue:10 — forbidden hardcoded hex color literal: "#123456"',
      'Sample.vue:14 — forbidden hardcoded hex color literal: "#def"',
      'Sample.vue:15 — forbidden hardcoded hex color literal: "#1234"',
      'Sample.vue:16 — forbidden hardcoded hex color literal: "#112233"',
      'Sample.vue:17 — forbidden hardcoded hex color literal: "#11223344"',
    ]);
  });

  it('catches hex colors on the same line as a valid Vue slot or CSS ID selector', () => {
    expect(
      scanSource(
        'Inline.vue',
        '<template #add><div class="bg-[#add]" /></template>'
      )
    ).toEqual(['Inline.vue:1 — forbidden hardcoded hex color literal: "#add"']);

    expect(scanSource('Inline.css', '#abc { color: #def; }')).toEqual([
      'Inline.css:1 — forbidden hardcoded hex color literal: "#def"',
    ]);
  });

  it('ignores hex literals inside HTML, block, and single-line comments while keeping exact line numbers', () => {
    const source = [
      '<!-- #abc -->',
      '/* #aabbcc */',
      '// #abcd',
      '<div class="bg-[#aabbccdd]" />',
    ].join('\n');

    expect(scanSource('Comments.vue', source)).toEqual([
      'Comments.vue:4 — forbidden hardcoded hex color literal: "#aabbccdd"',
    ]);
  });

  it('allows HTML/SVG/CSS ID references like href, xlink:href, a[href="#abc"], and filter: url(#abc) (L-04)', () => {
    const idReferences = [
      '<template>',
      '  <a href="#abc">Section</a>',
      '  <use xlink:href="#abc" />',
      '  <div style="filter: url(#abc)" />',
      '</template>',
      '<style scoped>',
      'a[href="#abc"] {',
      '  text-decoration: underline;',
      '}',
      "a[href='#def'] {",
      '  font-weight: 500;',
      '}',
      '.icon {',
      '  filter: url(#abc);',
      '  clip-path: url("#def");',
      "  mask: url('#1234');",
      '}',
      '</style>',
    ].join('\n');

    expect(scanSource('Refs.vue', idReferences)).toEqual([]);
  });

  it('catches real colors on the same line as ID references and inside @supports declarations (L-04)', () => {
    const supportsVar = [
      '<style scoped>',
      '@supports (color:var(--token,#def)) {',
      '  .box { display: block; }',
      '}',
      '</style>',
    ].join('\n');
    expect(scanSource('SupportsVar.vue', supportsVar)).toEqual([
      'SupportsVar.vue:2 — forbidden hardcoded hex color literal: "#def"',
    ]);

    const supportsGradient = [
      '<style scoped>',
      '@supports (background:linear-gradient(#abc,#def)) {',
      '  .box { display: block; }',
      '}',
      '</style>',
    ].join('\n');
    expect(scanSource('SupportsGrad.vue', supportsGradient)).toEqual([
      'SupportsGrad.vue:2 — forbidden hardcoded hex color literal: "#abc"',
    ]);

    const mixedSameLine = [
      '<template>',
      '  <a href="#abc" style="color: #def">Link</a>',
      '</template>',
      '<style scoped>',
      'a[href="#abc"] { color: #1234; }',
      '.icon { filter: url(#abc); color: #11223344; }',
      '</style>',
    ].join('\n');
    expect(scanSource('Mixed.vue', mixedSameLine)).toEqual([
      'Mixed.vue:2 — forbidden hardcoded hex color literal: "#def"',
      'Mixed.vue:5 — forbidden hardcoded hex color literal: "#1234"',
      'Mixed.vue:6 — forbidden hardcoded hex color literal: "#11223344"',
    ]);
  });

  it('allows CSS ID selectors inside @scope and @supports selector() while flagging hex colors in at-rule conditions (R4-L-02)', () => {
    const scopeSource = [
      '<style>',
      '@scope (#abc) to (#def) { a { opacity: 0.9 } }',
      '</style>',
    ].join('\n');
    expect(scanSource('Scope.vue', scopeSource)).toEqual([]);

    const supportsSelectorAndColor = [
      '<style>',
      '@supports selector(#abc) and',
      '  (color: #def) { .x {} }',
      '</style>',
    ].join('\n');
    expect(
      scanSource('SupportsSelector.vue', supportsSelectorAndColor)
    ).toEqual([
      'SupportsSelector.vue:3 — forbidden hardcoded hex color literal: "#def"',
    ]);

    const reversedSupports = [
      '<style>',
      '@supports (color: #def) and',
      '  selector(#abc) { .x {} }',
      '</style>',
    ].join('\n');
    expect(scanSource('ReversedSupports.vue', reversedSupports)).toEqual([
      'ReversedSupports.vue:2 — forbidden hardcoded hex color literal: "#def"',
    ]);

    const nestedScopeAndSupports = [
      '<style>',
      '@scope (#abc:not(#def)) to (.card > #123) { a { opacity: 0.9 } }',
      '@supports (selector(div:is(#abc) > #def)) and (color: var(--token, #123)) { .x {} }',
      '@supports not selector(#abc) and (background: linear-gradient(#def, #123)) { .y {} }',
      '</style>',
    ].join('\n');
    expect(scanSource('NestedAtRules.vue', nestedScopeAndSupports)).toEqual([
      'NestedAtRules.vue:3 — forbidden hardcoded hex color literal: "#123"',
      'NestedAtRules.vue:4 — forbidden hardcoded hex color literal: "#def"',
    ]);
  });

  it('reports exact line numbers for 3, 4, 6, and 8-char hex colors after a multiline comment', () => {
    const source = [
      '<style>',
      '.a { color: #abc; }',
      '/* multiline comment',
      '   ignoring #deadbeef */',
      '.b { color: #abcd; }',
      '.c { color: #aabbcc; }',
      '.d { color: #aabbccdd; }',
      '</style>',
    ].join('\n');

    expect(scanSource('MultilineComment.vue', source)).toEqual([
      'MultilineComment.vue:2 — forbidden hardcoded hex color literal: "#abc"',
      'MultilineComment.vue:5 — forbidden hardcoded hex color literal: "#abcd"',
      'MultilineComment.vue:6 — forbidden hardcoded hex color literal: "#aabbcc"',
      'MultilineComment.vue:7 — forbidden hardcoded hex color literal: "#aabbccdd"',
    ]);
  });
});
