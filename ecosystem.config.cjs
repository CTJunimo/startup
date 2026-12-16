const serviceName = process.env.DEPLOY_SERVICE || 'startup';
const envFile = `/home/ubuntu/.config/${serviceName}/${serviceName}.env`;

module.exports = {
  apps: [{
    name: serviceName,
    cwd: __dirname,
    script: 'index.js',
    node_args: `--env-file=${envFile}`,
    env: {
      NODE_ENV: 'production',
      PORT: '4000',
    },
  }],
};
