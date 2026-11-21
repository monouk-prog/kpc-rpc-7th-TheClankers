FROM koniot/clankers:melodic-v2

USER root

# 1. Pre-create mount parents, catkin workspace structure, and runtime directory.
# Setting ownership to clankers (1000:1000) prevents Docker runtime bind mounts
# from auto-creating missing parents as root:root.
# Pre-creating the symlink ensures container exec / postCreateCommand can chdir
# into /home/clankers/catkin_ws without "no such file or directory" errors.
RUN mkdir -p /home/clankers/kibo_melodic_ws/catkin_ws/src /tmp/runtime-clankers \
    && ln -sfn /home/clankers/kibo_melodic_ws/catkin_ws /home/clankers/catkin_ws \
    && chown -R 1000:1000 /home/clankers /tmp/runtime-clankers \
    && chmod 700 /tmp/runtime-clankers

# 2. Consolidate ROS Melodic & underlay environment setup in ~/.bashrc (without duplicates)
RUN if ! grep -qxF 'source /opt/ros/melodic/setup.bash' /home/clankers/.bashrc; then \
        echo 'source /opt/ros/melodic/setup.bash' >> /home/clankers/.bashrc; \
    fi \
    && if ! grep -q 'ros_python3_ws\|intball2_ws' /home/clankers/.bashrc; then \
        echo '([ -f /opt/ros_python3_ws/devel/setup.bash ] && source /opt/ros_python3_ws/devel/setup.bash || [ -f /opt/intball2_ws/Int-Ball2_platform_simulator/devel/setup.bash ] && source /opt/intball2_ws/Int-Ball2_platform_simulator/devel/setup.bash)' >> /home/clankers/.bashrc; \
    fi \
    && if ! grep -q 'catkin_ws/devel/setup.bash' /home/clankers/.bashrc; then \
        echo '([ -f /home/clankers/catkin_ws/devel/setup.bash ] && source /home/clankers/catkin_ws/devel/setup.bash || true)' >> /home/clankers/.bashrc; \
    fi \
    && chown 1000:1000 /home/clankers/.bashrc

# TurtleBot3 model (original Melodic v2 default)
ENV TURTLEBOT3_MODEL=waffle

# Ensure clankers UID/GID remains 1000:1000
USER clankers
WORKDIR /home/clankers/catkin_ws
