import { defineConfig } from 'astro/config'
import starlight from '@astrojs/starlight'
import shiki from './src/grammar.mjs'

export default defineConfig({
  site: 'https://ks250206.github.io',
  base: process.env.SHIKI_BASE || '/',
  trailingSlash: 'always',
  integrations: [
    starlight({
      title: 'Tehai',
      description: 'SQLite / PostgreSQL を使った Shiki 用永続ジョブキューライブラリ Tehai（手配）の公式ガイド',
      locales: { root: { label: '日本語', lang: 'ja' } },
      favicon: '/mark.svg',
      logo: { src: './public/mark.svg', alt: '' },
      social: [{ icon: 'github', label: 'GitHub', href: 'https://github.com/ks250206/tehai' }],
      customCss: ['./src/styles/theme.css'],
      expressiveCode: { shiki: { langs: [shiki] } },
      sidebar: [
        {
          label: 'ガイド',
          items: [
            'guide/start',
            'guide/queue',
            'guide/worker',
            'guide/retries-and-db',
          ],
        },
        {
          label: 'リファレンス',
          items: ['reference/api'],
        },
      ],
    }),
  ],
})
