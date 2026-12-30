import { defineConfig } from 'vite';
import path from 'path';

function silencePcmPlayerLog() {
    return {
        name: 'silence-pcm-player-log',
        transform(code, id) {
            if (id.includes('pcm-player') && code.includes('start vs current')) {
                return {
                    code: code.replace(/console\.log\([^)]*start vs current[^)]*\);?/g, ''),
                    map: null,
                };
            }
            return null;
        },
    };
}

export default defineConfig({
    base: './',
    define: {
        __BUILD_DATE__: JSON.stringify(
            new Date().toISOString().slice(0, 16).replace('T', ' ')
        ),
    },
    plugins: [silencePcmPlayerLog()],
    resolve: {
        alias: {
            'libsodium-wrappers': path.resolve(__dirname, 'node_modules/libsodium-wrappers/dist/modules/libsodium-wrappers.js'),
            'libsodium': path.resolve(__dirname, 'node_modules/libsodium/dist/modules/libsodium.js')
        }
    },
    build: {
        manifest: false,
        rollupOptions: {
            treeshake: false,
            output: {
                entryFileNames: `[name].js`,
                chunkFileNames: `[name].js`,
                assetFileNames: `[name].[ext]`,
            }
        }
    },
})