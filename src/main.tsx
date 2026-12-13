import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App';
import './styles.css';
import { initNativeApp } from './lib/native';

void initNativeApp();

createRoot(document.getElementById('root')!).render(<StrictMode><App /></StrictMode>);
